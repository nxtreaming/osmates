import Foundation

// The system's own settings, not a power assertion, so they hold across guest restarts; Windows checks what is in effect
// before it exits 0. Linux gets nothing: the library's desktops never lock or blank (ADR-0136, ADR-0156).
public enum SandboxScreen {
    public static let commandLimit = Duration.seconds(60)
    // ERROR_SUCCESS_REBOOT_REQUIRED: the guest took a setting Windows reads only when it starts.
    public static let restartCode: Int32 = 3010

    // Once a run, as soon as the agent answers.
    public static func machineCommands(for system: GuestOperatingSystem) -> [GuestCommand] {
        switch system {
        case .windows:
            [
                GuestCommand(
                    GuestCommand.powerShell(windowsMachineScript, program: WindowsGuestTool.powerShell.path),
                    environment: WindowsGuestTool.environment, timeout: commandLimit)
            ]
        case .macOS:
            [GuestCommand(["/usr/bin/pmset", "-a", "displaysleep", "0", "sleep", "0"], timeout: commandLimit)]
        case .linux, .freeBSD:
            []
        }
    }

    // The screen saver is per account. The name goes to the agent as a field on Windows and as $1 on macOS, never into a
    // script.
    public static func accountCommands(for system: GuestOperatingSystem, user: String) throws -> [GuestCommand] {
        switch system {
        case .windows:
            return [
                GuestCommand(
                    GuestCommand.powerShell(windowsAccountScript, program: WindowsGuestTool.powerShell.path),
                    user: user, timeout: commandLimit, runsOnDesktop: true)
            ]
        case .macOS:
            try GuestUserName.validate(user)
            let script =
                #"exec /bin/launchctl asuser "$(/usr/bin/id -u "$1")" /usr/bin/sudo -u "$1" "#
                + "/usr/bin/defaults -currentHost write com.apple.screensaver idleTime -int 0"
            return [GuestCommand(["/bin/sh", "-c", script, "sh", user], timeout: commandLimit)]
        case .linux, .freeBSD:
            return []
        }
    }

    // A failed command in words: the program, how it ended and the start of what it said, which is the guest's, without
    // Windows PowerShell's CLIXML.
    public static func failure(of command: GuestCommand, _ result: GuestCommandResult) -> String {
        let ended =
            if result.timedOut {
                "did not end within \(command.timeout.components.seconds) s"
            } else if let code = result.exitCode {
                "exited with \(code)"
            } else {
                "ended by signal \(result.signal ?? 0)"
            }
        let text = PowerShellStandardError.text(of: result.standardError)
        let said = String(decoding: text.utf8.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let program = GuestFile.lastComponent(of: command.arguments.first ?? "")
        return "\(program) \(ended)" + (said.isEmpty ? "" : ": \(said)")
    }

    // Microsoft documents that a change to "Interactive logon: Machine inactivity limit" needs a restart. Reasons go
    // out as UTF-8, as Windows PowerShell writes in the console's OEM code page.
    static let windowsMachineScript = #"""
        function Say([string] $text) {
          $bytes = [Text.Encoding]::UTF8.GetBytes($text)
          $out = [Console]::OpenStandardError()
          $out.Write($bytes, 0, $bytes.Length)
          $out.Flush()
        }
        try {
          $powercfg = Join-Path $env:SystemRoot 'System32\powercfg.exe'
          $changes = @(
            @('/change', 'monitor-timeout-ac', '0'), @('/change', 'monitor-timeout-dc', '0'),
            @('/change', 'standby-timeout-ac', '0'), @('/change', 'standby-timeout-dc', '0'),
            @('/setacvalueindex', 'SCHEME_CURRENT', 'SUB_VIDEO', 'VIDEOCONLOCK', '0'),
            @('/setdcvalueindex', 'SCHEME_CURRENT', 'SUB_VIDEO', 'VIDEOCONLOCK', '0'),
            @('/setacvalueindex', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '0'),
            @('/setdcvalueindex', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '0'),
            @('/setactive', 'SCHEME_CURRENT'))
          foreach ($change in $changes) {
            & $powercfg @change | Out-Null
            if ($LASTEXITCODE -ne 0) { Say "powercfg $($change -join ' ') exited with $LASTEXITCODE"; exit 1 }
          }
          $problems = @()
          $policies = 'HKLM:\SOFTWARE\Policies\Microsoft\Power\PowerSettings'
          $timeouts = @(
            @('3C0BC021-C8A8-4E07-A973-6B14CBCB2B7E', 'turns the display off'),
            @('29F6C1DB-86DA-48C5-9FDB-F2B67B1F44DA', 'puts Windows to sleep'))
          foreach ($timeout in $timeouts) {
            $policy = Get-ItemProperty -LiteralPath (Join-Path $policies $timeout[0]) -ErrorAction SilentlyContinue
            foreach ($index in 'ACSettingIndex', 'DCSettingIndex') {
              if ($policy.$index) { $problems += "a Group Policy $($timeout[1]) after $($policy.$index) s" }
            }
          }
          $system = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
          $limit = (Get-ItemProperty -LiteralPath $system -ErrorAction SilentlyContinue).InactivityTimeoutSecs
          if ($limit) {
            Set-ItemProperty -LiteralPath $system -Name InactivityTimeoutSecs -Value 0 -Type DWord -ErrorAction Stop
            $problems += "the machine inactivity limit locks Windows after $limit s until it next starts"
            Say ($problems -join '; ')
            exit 3010
          }
          if ($problems.Count -gt 0) { Say ($problems -join '; '); exit 1 }
        } catch {
          Say $_.Exception.Message
          exit 1
        }
        """#

    // SystemParametersInfo changes the running session too, which the registry value alone would not until sign-in.
    static let windowsAccountScript = #"""
        function Say([string] $text) {
          $bytes = [Text.Encoding]::UTF8.GetBytes($text)
          $out = [Console]::OpenStandardError()
          $out.Write($bytes, 0, $bytes.Length)
          $out.Flush()
        }
        try {
          Add-Type -Namespace OSMates -Name ScreenSaver -ErrorAction Stop -MemberDefinition '
            [DllImport("user32.dll", SetLastError = true)]
            public static extern bool SystemParametersInfo(uint action, uint parameter, ref int value, uint update);'
          $value = 0
          foreach ($set in @(0x11, 0x77)) {
            if (-not [OSMates.ScreenSaver]::SystemParametersInfo($set, 0, [ref] $value, 3)) {
              $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
              Say "SystemParametersInfo $set failed with $code"
              exit 1
            }
          }
          $problems = @()
          $checks = @(@(0x10, 'the screen saver is on'), @(0x76, 'the screen saver asks for a password'))
          foreach ($check in $checks) {
            $value = 0
            if (-not [OSMates.ScreenSaver]::SystemParametersInfo($check[0], 0, [ref] $value, 0) -or $value -ne 0) {
              $problems += $check[1]
            }
          }
          $desktop = 'HKCU:\Software\Policies\Microsoft\Windows\Control Panel\Desktop'
          $policy = Get-ItemProperty -LiteralPath $desktop -ErrorAction SilentlyContinue
          if ($policy.ScreenSaveActive -eq '1') { $problems += 'a Group Policy turns the screen saver on' }
          if ($problems.Count -gt 0) { Say ($problems -join '; '); exit 1 }
        } catch {
          Say $_.Exception.Message
          exit 1
        }
        """#
}
