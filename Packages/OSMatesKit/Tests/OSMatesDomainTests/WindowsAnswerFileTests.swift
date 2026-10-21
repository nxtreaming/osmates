import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct WindowsAnswerFileTests {
    let answers = WindowsAnswerFile(computerName: "DEV", user: "dat", password: "p<&>\"'word", scale: 2)

    func document() throws -> XMLDocument {
        try XMLDocument(xmlString: answers.text)
    }

    func values(_ path: String) throws -> [String] {
        try document().nodes(forXPath: path).compactMap(\.stringValue)
    }

    @Test func isWellFormedAndHasEveryPassOfSetup() throws {
        #expect(
            try values("/*[local-name()='unattend']/*[local-name()='settings']/@pass") == [
                "windowsPE", "specialize", "oobeSystem",
            ])
        #expect(try values("//*[local-name()='component']/@processorArchitecture").allSatisfy { $0 == "arm64" })
    }

    @Test func installsTheEditionToTheFirstDiskWithoutActivatingIt() throws {
        #expect(try values("//*[local-name()='DiskConfiguration']//*[local-name()='DiskID']") == ["0"])
        #expect(try values("//*[local-name()='CreatePartition']/*[local-name()='Type']") == ["EFI", "MSR", "Primary"])
        #expect(try values("//*[local-name()='MetaData']/*[local-name()='Value']") == ["Windows 11 Pro"])
        #expect(try values("//*[local-name()='ProductKey']/*[local-name()='Key']") == [WindowsAnswerFile.setupKey])
    }

    @Test func createsTheAccountAndShutsDownAtItsFirstLogon() throws {
        #expect(try values("//*[local-name()='ComputerName']") == ["DEV"])
        #expect(try values("//*[local-name()='LocalAccount']/*[local-name()='Name']") == ["dat"])
        #expect(try values("//*[local-name()='LocalAccount']/*[local-name()='Group']") == ["Administrators"])
        // The password comes back whole from its escaped form, for the account and for its one automatic logon.
        #expect(try values("//*[local-name()='Password']/*[local-name()='Value']") == ["p<&>\"'word", "p<&>\"'word"])
        #expect(try values("//*[local-name()='AutoLogon']/*[local-name()='LogonCount']") == ["1"])
        // The boot manager's documented options for the firmware's highest display mode, and for Windows RE after a
        // failed start, which reverts and clean restarts do not trigger (ADR-0060); no hibernation, so no Fast Startup;
        // nothing at the critical battery level on battery, where the Mac's own sleep holds the machine (ADR-0050);
        // the drivers of the virtio GPU, network device and file system, WinFsp and the shares' service as upstream
        // sets it up, with no trigger and restarted when it fails, and the agent, from the disc the answer file is on;
        // the GPU's display alone at the machine's scale; Secure Boot's servicing (ADR-0051); then the shutdown.
        #expect(
            try values("//*[local-name()='SynchronousCommand']/*[local-name()='CommandLine']") == [
                "bcdedit.exe /set {globalsettings} highestmode on",
                "bcdedit.exe /set {default} bootstatuspolicy DisplayBootFailures",
                "powercfg.exe /hibernate off",
                "powercfg.exe /setdcvalueindex SCHEME_CURRENT SUB_BATTERY BATACTIONCRIT 0",
                Self.onItsDisc(
                    "viogpudo\\viogpudo.inf", "pnputil.exe /add-driver %d:\\viogpudo\\viogpudo.inf /install"),
                Self.onItsDisc("netkvm\\netkvm.inf", "pnputil.exe /add-driver %d:\\netkvm\\netkvm.inf /install"),
                Self.onItsDisc("viofs\\viofs.inf", "pnputil.exe /add-driver %d:\\viofs\\viofs.inf /install"),
                Self.onItsDisc(
                    "winfsp\\winfsp-2.1.25156.msi",
                    "start \"\" /wait msiexec.exe /i %d:\\winfsp\\winfsp-2.1.25156.msi /qn /norestart"),
                "cmd.exe /c if not exist \"C:\\Program Files\\OSMates\" mkdir \"C:\\Program Files\\OSMates\"",
                Self.onItsDisc(
                    "viofs\\virtiofs.exe",
                    "copy /y %d:\\viofs\\virtiofs.exe \"C:\\Program Files\\OSMates\\virtiofs.exe\""),
                "reg.exe add HKLM\\Software\\VirtIO-FS /v CaseInsensitive /t REG_DWORD /d 1 /f",
                "reg.exe add HKLM\\Software\\VirtIO-FS /v FileSystemName /t REG_SZ /d NTFS /f",
                "sc.exe create VirtioFsSvc binPath= \"\\\"C:\\Program Files\\OSMates\\virtiofs.exe\\\"\" start= auto "
                    + "depend= VirtioFsDrv DisplayName= \"VirtIO-FS Service\"",
                "sc.exe failure VirtioFsSvc reset= 86400 actions= restart/5000/restart/5000/restart/5000",
                Self.onItsDisc("osmates-agent.exe", "%d:\\osmates-agent.exe install"),
                Self.onItsDisc("osmates-agent.exe", "%d:\\osmates-agent.exe display --scale 2"),
                "reg.exe add HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecureBoot /v AvailableUpdates /t REG_DWORD "
                    + "/d 0x5944 /f",
                "shutdown.exe /s /t 0",
            ])
    }

    // From specialize on, Windows reads the real-time clock in its zone; nothing reaches Windows PE's (ADR-0065).
    @Test func setsTheTimeZoneInSpecializeAndOOBE() throws {
        func zones(_ pass: String) throws -> [String] {
            try values("//*[local-name()='settings'][@pass='\(pass)']//*[local-name()='TimeZone']")
        }
        #expect(try zones("specialize") == ["UTC"])
        #expect(try zones("oobeSystem") == ["UTC"])
        #expect(try zones("windowsPE").isEmpty)
    }

    // Right before the shutdown, so that Windows services Secure Boot at the next starts (ADR-0051).
    @Test func asksWindowsToServiceSecureBoot() throws {
        let commands = try values("//*[local-name()='SynchronousCommand']/*[local-name()='CommandLine']")
        #expect(
            Array(commands.suffix(2)) == [
                "reg.exe add HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecureBoot /v AvailableUpdates /t REG_DWORD "
                    + "/d 0x5944 /f",
                "shutdown.exe /s /t 0",
            ])
    }

    // The console lines of EDK2's PlatformBmPrintScLib, which the guest also writes to.
    @Test func readsWhetherTheFirmwareStartedSetup() {
        let path = "from PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0)"
        let loading = "\u{1B}[2J\u{1B}[01;01HBdsDxe: loading Boot0080 \"Windows Setup\" \(path)\r\n"
        let starting = "BdsDxe: starting Boot0080 \"Windows Setup\" \(path)\r\n"
        #expect(WindowsInstallation.setupStart(in: "") == nil)
        #expect(WindowsInstallation.setupStart(in: loading) == nil)
        #expect(
            WindowsInstallation.setupStart(
                in: "BdsDxe: starting Boot0001 \"UEFI OSMates OSMates DVD-ROM Drive 1\" \(path)\r\n") == nil)
        #expect(WindowsInstallation.setupStart(in: loading + starting) == .started)
        #expect(
            WindowsInstallation.setupStart(
                in: loading + "BdsDxe: failed to load Boot0080 \"Windows Setup\" \(path): Not Found\r\n")
                == .failed("Not Found"))
        #expect(
            WindowsInstallation.setupStart(
                in: loading + starting
                    + "BdsDxe: failed to start Boot0080 \"Windows Setup\" \(path): Security Violation\r\n")
                == .failed("Security Violation"))
        for status in ["Not\u{1B}[2J Found", "Error 0x80000002", String(repeating: "a", count: 41)] {
            #expect(
                WindowsInstallation.setupStart(
                    in: "BdsDxe: failed to start Boot0080 \"Windows Setup\" \(path): \(status)\r\n") == .failed(""))
        }
    }

    @Test func theFirstLogonDisplayCommandCarriesTheScale() throws {
        let standard = WindowsAnswerFile(computerName: "DEV", user: "dat", password: "secret", scale: 1)
        let commands = try XMLDocument(xmlString: standard.text)
            .nodes(forXPath: "//*[local-name()='SynchronousCommand']/*[local-name()='CommandLine']")
            .compactMap(\.stringValue)
        #expect(commands.contains(Self.onItsDisc("osmates-agent.exe", "%d:\\osmates-agent.exe display --scale 1")))
    }

    static func onItsDisc(_ file: String, _ command: String) -> String {
        "cmd.exe /c for %d in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do @if exist %d:\\\(file) \(command)"
    }

    @Test func startsTheSharesServiceWithoutATrigger() {
        #expect(!answers.text.contains("triggerinfo"))
    }

    @Test func passesOverNoHardwareRequirement() {
        // The registry keys and settings that make Setup skip its checks.
        for bypass in ["LabConfig", "BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck", "RunSynchronous"] {
            #expect(!answers.text.contains(bypass))
        }
    }
}
