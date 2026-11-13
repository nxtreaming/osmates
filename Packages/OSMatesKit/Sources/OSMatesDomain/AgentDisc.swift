import Foundation

// The OSMATES disc: this build's Windows agent and two scripts, and its Linux agent with `osmates-install`. Prepare for
// OSMates readies a Windows 11 machine in another app for its import; Install OSMates installs the agent in an
// imported Windows machine that was not prepared (ADR-0117). Both are CRLF and ASCII, made from the same steps, and
// neither calls the other. `osmates-install` installs the Linux agent and its unit in either, and touches no account
// (ADR-0147 point 3).
public enum AgentDisc {
    public static let volumeName = "OSMATES"
    public static let agentFileName = WindowsAnswerFile.agentFileName
    public static let prepareFileName = "Prepare for OSMates.cmd"
    public static let installFileName = "Install OSMates.cmd"
    public static let linuxAgentFileName = CloudInitSeed.agentFileName
    public static let linuxInstallFileName = CloudInitSeed.installScriptName
    public static let defaultSaveName = "OSMates Preparation.iso"

    // What an imported Windows machine whose agent never answered is told.
    public static let windowsNeverAnsweredHint =
        "Its guest agent is not installed: sign in to Windows, open the OSMATES drive and run Install OSMates."

    // As root in an imported Linux guest, from the disc.
    public static let linuxInstallCommand =
        "d=$(findfs LABEL=\(volumeName)) && mount -o ro \"$d\" /mnt && sh /mnt/\(linuxInstallFileName); umount /mnt"

    public static let linuxNeverAnsweredHint =
        "Its guest agent is not installed. As root in the guest: \(linuxInstallCommand)"

    // macOS' agent installs from the guest tools share, which the machine has at cold starts until its agent answered.
    public static let macOSNeverAnsweredHint =
        "Its guest agent is not installed: sign in to macOS, open My Shared Files and run OSMates Agent.pkg."

    // What an imported machine whose agent never answered is told, by its system.
    public static func neverAnsweredHint(for system: GuestOperatingSystem) -> String {
        switch system {
        case .windows: windowsNeverAnsweredHint
        case .linux: linuxNeverAnsweredHint
        case .macOS: macOSNeverAnsweredHint
        case .freeBSD: GuestOperatingSystem.noGuestAgentReason
        }
    }

    // A stop at 0x7B before the agent ever answered, on an imported machine (ADR-0117).
    public static let inaccessibleBootDevice: UInt32 = 0x7B
    public static let inaccessibleBootDeviceHint =
        "Windows did not find its disk driver: start the old machine in its app, run Prepare for OSMates from the "
        + "OSMATES disc and import it again."

    public static var prepareScript: String {
        script(elevation + agentStep + settingsSteps + prepareSteps)
    }

    public static var installScript: String {
        script(
            elevation + agentStep + settingsSteps + [
                "echo.",
                "echo Done. The drivers follow by themselves in a few minutes.",
                "pause",
            ])
    }

    // The scripts by their names on the disc, beside the agents.
    public static var scripts: [(name: String, contents: Data)] {
        [
            (prepareFileName, Data(prepareScript.utf8)), (installFileName, Data(installScript.utf8)),
            (linuxInstallFileName, Data(CloudInitSeed.installScript(user: nil).utf8)),
        ]
    }

    private static func script(_ lines: [String]) -> String {
        (["@echo off", "setlocal"] + lines).map { $0 + "\r\n" }.joined()
    }

    // A script started without an administrator's token starts itself again with one, through UAC. fltmc answers only
    // an administrator, whichever services run; net session also fails while the Server service is stopped.
    static let elevation = [
        "fltmc >nul 2>&1",
        "if errorlevel 1 (",
        "  echo OSMates needs an administrator: Windows asks to run this as one.",
        "  powershell.exe -NoProfile -Command \"Start-Process -FilePath '%~f0' -Verb RunAs\"",
        "  exit /b",
        ")",
    ]

    // An install over an existing service waits for a hello no other app gives, so it runs only without the service.
    static let agentStep = [
        "echo Installing OSMates' agent.",
        "sc.exe query OSMatesAgent >nul 2>&1",
        "if %errorlevel% equ 1060 (",
        "  \"%~dp0\(agentFileName)\" install",
        "  if errorlevel 1 (echo The agent did not install. If Smart App Control is on, it blocks the agent.) "
            + "else (echo The agent is installed.)",
        ") else (",
        "  echo The agent is installed already.",
        ")",
    ]

    // Each of the first logon's machine settings, with its outcome; a failure does not stop the rest.
    static var settingsSteps: [String] {
        ["echo Applying OSMates' machine settings."]
            + WindowsAnswerFile.machineSettings.map { command in
                let name = command.split(separator: " ").prefix(3).joined(separator: " ")
                return "\(command) >nul 2>&1 && echo Done: \(name) || echo Failed: \(name)"
            }
    }

    // Microsoft's boot-start step for stornvme, BitLocker suspended for one start when it protects the system drive,
    // the system UUID shown and copied, and a full shutdown.
    static let prepareSteps = [
        "sc.exe config stornvme start= boot >nul 2>&1 && echo Done: the NVMe driver starts at boot. "
            + "|| echo Failed: the NVMe driver could not be set to start at boot.",
        "powershell.exe -NoProfile -Command \"if ((Get-CimInstance -Namespace root/cimv2/Security/"
            + "MicrosoftVolumeEncryption -ClassName Win32_EncryptableVolume | Where-Object { $_.DriveLetter -eq "
            + "$env:SystemDrive }).ProtectionStatus -eq 1) { exit 1 }\"",
        "if errorlevel 1 (",
        "  manage-bde.exe -protectors -disable %SystemDrive% -RebootCount 1 >nul 2>&1 && echo Done: BitLocker is "
            + "suspended for one start. || echo Failed: BitLocker could not be suspended.",
        ") else (",
        "  echo BitLocker does not protect %SystemDrive%.",
        ")",
        "echo.",
        "echo This machine's system UUID, which OSMates asks for. It is on the clipboard too:",
        "powershell.exe -NoProfile -Command \"$u = (Get-CimInstance Win32_ComputerSystemProduct).UUID; "
            + "Write-Output $u; Set-Clipboard -Value $u\"",
        "echo.",
        "echo Shut this machine down now and do not start it again in its app.",
        "pause",
        "shutdown.exe /s /t 0",
    ]
}
