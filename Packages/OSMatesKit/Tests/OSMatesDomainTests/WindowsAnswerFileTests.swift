import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct WindowsAnswerFileTests {
    static let pro = WindowsSetup(
        imageIndex: 3, imageEditionID: "Professional", edition: "Professional", build: "26300.9457",
        language: "en-US", region: "en-US", keyboards: ["0409:00000409"], timeZone: "UTC")
    let answers = WindowsAnswerFile(
        computerName: "DEV", user: "me", password: "p<&>\"'word", scale: 2, setup: Self.pro)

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
        #expect(try values("//*[local-name()='MetaData']/*[local-name()='Key']") == ["/IMAGE/INDEX"])
        #expect(try values("//*[local-name()='MetaData']/*[local-name()='Value']") == ["3"])
        #expect(
            try values("//*[local-name()='UserData']/*[local-name()='ProductKey']/*[local-name()='Key']") == [
                "W269N-WFGWX-YVC9B-4J6C9-T83GX"
            ])
        // Only the person's key activates, in specialize.
        #expect(try values("//*[local-name()='settings'][@pass='specialize']//*[local-name()='ProductKey']").isEmpty)
    }

    func text(_ setup: WindowsSetup, productKey: String? = nil) -> String {
        WindowsAnswerFile(
            computerName: "DEV", user: "me", password: "secret", scale: 1, setup: setup, productKey: productKey
        ).text
    }

    func values(_ path: String, in text: String) throws -> [String] {
        try XMLDocument(xmlString: text).nodes(forXPath: path).compactMap(\.stringValue)
    }

    // Pro's image and its setup key install; the edition's key upgrades it at the first logon, last before the shutdown.
    @Test func installsEducationAsProUpgradedAtTheFirstLogon() throws {
        var setup = Self.pro
        setup.edition = "Education"
        setup.upgradeKey = "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2"
        let text = text(setup)
        #expect(try values("//*[local-name()='MetaData']/*[local-name()='Value']", in: text) == ["3"])
        #expect(
            try values("//*[local-name()='UserData']//*[local-name()='Key']", in: text) == [
                "W269N-WFGWX-YVC9B-4J6C9-T83GX"
            ])
        let commands = try values("//*[local-name()='SynchronousCommand']/*[local-name()='CommandLine']", in: text)
        #expect(
            Array(commands.suffix(2)) == [
                Self.step("changepk.exe /ProductKey NW6C2-QMPVW-D7KKK-3GKT6-VCFB2", "edition"), Self.shutdown,
            ])
        #expect(!text.contains("slmgr"))
    }

    // The person's key selects the image and activates once online; it is escaped like any value.
    @Test func installsHomeWithThePersonsKey() throws {
        var setup = Self.pro
        setup.imageIndex = 1
        setup.imageEditionID = "Core"
        setup.edition = "Core"
        setup.usesProductKey = true
        let text = text(setup, productKey: "ABCDE-FGHIJ-KLMNO-PQRST-UVW<&")
        #expect(
            try values("//*[local-name()='UserData']//*[local-name()='Key']", in: text) == [
                "ABCDE-FGHIJ-KLMNO-PQRST-UVW<&"
            ])
        #expect(
            try values("//*[local-name()='settings'][@pass='specialize']//*[local-name()='ProductKey']", in: text) == [
                "ABCDE-FGHIJ-KLMNO-PQRST-UVW<&"
            ])
        #expect(try values("//*[local-name()='MetaData']/*[local-name()='Value']", in: text) == ["1"])
        #expect(!text.contains("W269N"))
    }

    @Test func takesTheLanguageRegionKeyboardsAndZone() throws {
        var setup = Self.pro
        setup.language = "de-DE"
        setup.region = "en-DE"
        setup.keyboards = ["0409:0000040C", "0409:00000409"]
        setup.timeZone = "SE Asia Standard Time"
        let text = text(setup)
        for pass in ["windowsPE", "oobeSystem"] {
            let settings = "//*[local-name()='settings'][@pass='\(pass)']"
            #expect(try values("\(settings)//*[local-name()='UILanguage']", in: text).allSatisfy { $0 == "de-DE" })
            #expect(try values("\(settings)//*[local-name()='SystemLocale']", in: text) == ["de-DE"])
            #expect(try values("\(settings)//*[local-name()='UserLocale']", in: text) == ["en-DE"])
            #expect(
                try values("\(settings)//*[local-name()='InputLocale']", in: text) == ["0409:0000040C;0409:00000409"])
        }
        for pass in ["specialize", "oobeSystem"] {
            #expect(
                try values("//*[local-name()='settings'][@pass='\(pass)']//*[local-name()='TimeZone']", in: text) == [
                    "SE Asia Standard Time"
                ])
        }
    }

    @Test func createsTheAccountAndShutsDownAtItsFirstLogon() throws {
        #expect(try values("//*[local-name()='ComputerName']") == ["DEV"])
        #expect(try values("//*[local-name()='LocalAccount']/*[local-name()='Name']") == ["me"])
        #expect(try values("//*[local-name()='LocalAccount']/*[local-name()='Group']") == ["Administrators"])
        // The password comes back whole from its escaped form, for the account and for its one automatic logon.
        #expect(try values("//*[local-name()='Password']/*[local-name()='Value']") == ["p<&>\"'word", "p<&>\"'word"])
        #expect(try values("//*[local-name()='AutoLogon']/*[local-name()='LogonCount']") == ["1"])
        // The boot manager's documented options for the firmware's highest display mode, and for Windows RE after a
        // failed start, which reverts and clean restarts do not trigger (ADR-0060); no hibernation, so no Fast Startup;
        // nothing at the critical battery level on battery, where the Mac's own sleep holds the machine (ADR-0050); the
        // account's password never to expire; the drivers of the virtio GPU, network device and file system, WinFsp and
        // the shares' service as upstream sets it up, with no trigger and restarted when it fails, and the agent, from
        // the disc the answer file is on; the GPU's display alone at the machine's scale; the account's language list
        // with the chosen keyboards alone, then the region's format and home location, which the sign-in screen and
        // new accounts take too (ADR-0115); Secure Boot's servicing (ADR-0051); then the shutdown, unless a step
        // recorded its failure (ADR-0072).
        #expect(
            try values("//*[local-name()='SynchronousCommand']/*[local-name()='CommandLine']") == [
                Self.step("bcdedit.exe /set {globalsettings} highestmode on", "boot-manager"),
                Self.step("bcdedit.exe /set {default} bootstatuspolicy DisplayBootFailures", "boot-manager"),
                Self.step("powercfg.exe /hibernate off", "power"),
                Self.step("powercfg.exe /setdcvalueindex SCHEME_CURRENT SUB_BATTERY BATACTIONCRIT 0", "power"),
                Self.step(Self.powerShell("Set-LocalUser -Name 'me' -PasswordNeverExpires $true"), "password"),
                Self.onItsDisc(
                    "viogpudo\\viogpudo.inf", "pnputil.exe /add-driver %d:\\viogpudo\\viogpudo.inf /install",
                    "viogpudo",
                    codes: Self.pnputil),
                Self.onItsDisc(
                    "netkvm\\netkvm.inf", "pnputil.exe /add-driver %d:\\netkvm\\netkvm.inf /install", "netkvm",
                    codes: Self.pnputil),
                Self.onItsDisc(
                    "viofs\\viofs.inf", "pnputil.exe /add-driver %d:\\viofs\\viofs.inf /install", "viofs",
                    codes: Self.pnputil),
                Self.onItsDisc(
                    "winfsp\\winfsp-2.1.25156.msi",
                    "start \"\" /wait msiexec.exe /i %d:\\winfsp\\winfsp-2.1.25156.msi /qn /norestart", "winfsp",
                    codes: [0, 1638, 1641, 3010]),
                Self.step(
                    "if not exist \"C:\\Program Files\\OSMates\" mkdir \"C:\\Program Files\\OSMates\"", "virtiofs"),
                Self.onItsDisc(
                    "viofs\\virtiofs.exe",
                    "copy /y %d:\\viofs\\virtiofs.exe \"C:\\Program Files\\OSMates\\virtiofs.exe\"", "virtiofs"),
                Self.step(
                    "reg.exe add HKLM\\Software\\VirtIO-FS /v CaseInsensitive /t REG_DWORD /d 1 /f", "shares-service"),
                Self.step(
                    "reg.exe add HKLM\\Software\\VirtIO-FS /v FileSystemName /t REG_SZ /d NTFS /f", "shares-service"),
                Self.step(Self.powerShell(Self.mountPoint), "shares-service"),
                Self.step(
                    "sc.exe create VirtioFsSvc binPath= \"\\\"C:\\Program Files\\OSMates\\virtiofs.exe\\\"\" start= auto "
                        + "depend= VirtioFsDrv DisplayName= \"VirtIO-FS Service\"", "shares-service"),
                Self.step(
                    "sc.exe failure VirtioFsSvc reset= 86400 actions= restart/5000/restart/5000/restart/5000",
                    "shares-service"),
                Self.onItsDisc("osmates-agent.exe", "%d:\\osmates-agent.exe install", "agent"),
                Self.onItsDisc("osmates-agent.exe", "%d:\\osmates-agent.exe display --scale 2", "display"),
                Self.step(
                    Self.languageList(
                        "$l = New-WinUserLanguageList 'en-US'", "foreach ($x in $l) { $x.InputMethodTips.Clear() }",
                        "$l[0].InputMethodTips.Add('0409:00000409')", "Set-WinUserLanguageList $l -Force"),
                    "keyboards"),
                Self.step(Self.region("en-US"), "region"),
                Self.step(
                    "reg.exe add HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecureBoot /v AvailableUpdates /t REG_DWORD "
                        + "/d 0x5944 /f", "secure-boot"),
                Self.shutdown,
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
                Self.step(
                    "reg.exe add HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecureBoot /v AvailableUpdates /t REG_DWORD "
                        + "/d 0x5944 /f", "secure-boot"),
                Self.shutdown,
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
        let standard = WindowsAnswerFile(
            computerName: "DEV", user: "me", password: "secret", scale: 1, setup: Self.pro)
        let commands = try XMLDocument(xmlString: standard.text)
            .nodes(forXPath: "//*[local-name()='SynchronousCommand']/*[local-name()='CommandLine']")
            .compactMap(\.stringValue)
        #expect(
            commands.contains(
                Self.onItsDisc("osmates-agent.exe", "%d:\\osmates-agent.exe display --scale 1", "display")))
    }

    static let record = "C:\\Windows\\Setup\\osmates-first-logon.txt"
    static let shutdown = "cmd.exe /c if not exist \"\(record)\" shutdown.exe /s /t 0"
    static let pnputil = [0, 259, 1641, 3010]

    // The command, then its step's name appended to the record unless it exited 0.
    static func step(_ command: String, _ name: String) -> String {
        "cmd.exe /v:on /c (\(command)) & if !errorlevel! neq 0 (echo \(name))>>\"\(record)\""
    }

    // The command on the disc that has the file, then its step's name appended unless it exited with one of `codes`;
    // a file on no disc fails it.
    static func onItsDisc(_ file: String, _ command: String, _ name: String, codes: [Int] = [0]) -> String {
        "cmd.exe /v:on /c set rc=missing& (for %d in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do @if exist "
            + "%d:\\\(file) (\(command) & set rc=!errorlevel!)) & " + codes.map { "if !rc! neq \($0) " }.joined()
            + "(echo \(name))>>\"\(record)\""
    }

    static func powerShell(_ statements: String...) -> String {
        powerShell(statements)
    }

    static func powerShell(_ statements: [String]) -> String {
        let script = (["$ErrorActionPreference = 'Stop'"] + statements).joined(separator: "; ")
        return "powershell.exe -NoProfile -NonInteractive -Command \"\(script)\""
    }

    // The letter MountPoint names while it is free, else the first free one from Z down (ADR-0043).
    static let mountPoint = [
        "$k = 'HKLM:\\Software\\VirtIO-FS'",
        "if (-not (Test-Path $k)) { New-Item -Path $k | Out-Null }",
        "$v = [string](Get-ItemProperty -Path $k -Name MountPoint -ErrorAction SilentlyContinue).MountPoint",
        "$used = @([IO.Directory]::GetLogicalDrives() | ForEach-Object { $_.Substring(0, 1).ToUpper() })",
        "$kept = @(if ($v.Length -eq 6 -and $v.StartsWith('\\\\.\\') -and $v.EndsWith(':')) "
            + "{ $v.Substring(4, 1).ToUpper() })",
        "$free = @($kept + [string[]][char[]]'ZYXWVUTSRQPONMLKJIHGFED' | Where-Object { "
            + "'DEFGHIJKLMNOPQRSTUVWXYZ'.Contains($_) -and $used -notcontains $_ }) | Select-Object -First 1",
        "if (-not $free) { throw 'every drive letter from D to Z is taken' }",
        "New-ItemProperty -Path $k -Name MountPoint -PropertyType String -Value ('\\\\.\\' + $free + ':') -Force "
            + "| Out-Null",
    ]

    static func languageList(_ statements: String...) -> String {
        powerShell(statements)
    }

    static func region(_ tag: String) -> String {
        powerShell(
            "Set-Culture '\(tag)'", "Set-WinHomeLocation -GeoId ([Globalization.RegionInfo]::new('\(tag)').GeoId)",
            "Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true")
    }

    func firstLogonCommands(_ setup: WindowsSetup) throws -> [String] {
        try values("//*[local-name()='SynchronousCommand']/*[local-name()='CommandLine']", in: text(setup))
    }

    // Region en-DE would add en-GB with the German keyboard beside the chosen AZERTY, which stays alone.
    @Test func keepsTheChosenKeyboardsAloneWhateverTheRegion() throws {
        var setup = Self.pro
        setup.region = "en-DE"
        setup.keyboards = ["0409:0000040C"]
        #expect(
            try firstLogonCommands(setup).contains(
                Self.step(
                    Self.languageList(
                        "$l = New-WinUserLanguageList 'en-US'", "foreach ($x in $l) { $x.InputMethodTips.Clear() }",
                        "$l[0].InputMethodTips.Add('0409:0000040C')", "Set-WinUserLanguageList $l -Force"),
                    "keyboards")))
        #expect(setup.languageList.map { $0.tag } == ["en-US"])
    }

    // Set-WinUserLanguageList resets the account's format to the display language's, so the region's format and home
    // location follow the list, by the region's tag, for en-DE's LCID-less locale as for any.
    @Test func setsTheRegionsFormatAfterTheLanguageList() throws {
        for (region, keyboards) in [("en-DE", ["0409:0000040C"]), ("ca-ES-valencia", ["0403:0000040A"])] {
            var setup = Self.pro
            setup.region = region
            setup.keyboards = keyboards
            let commands = try firstLogonCommands(setup)
            let list = try #require(commands.firstIndex { $0.contains("Set-WinUserLanguageList") })
            #expect(commands[list + 1] == Self.step(Self.region(region), "region"))
            #expect(commands.count { $0.contains("Set-Culture") } == 1)
        }
    }

    // Other input languages follow the display language with their keyboards; InputLocale's first stays the default.
    @Test func listsTheDisplayLanguageFirstAndEachKeyboardUnderItsLanguage() throws {
        var setup = Self.pro
        setup.language = "fr-FR"
        setup.keyboards = ["0407:00000407", "040C:0000040C", "0407:00010407", "0409:00000409"]
        let list = setup.languageList
        #expect(list.map { $0.tag } == ["fr-FR", "de-DE", "en-US"])
        #expect(
            list.map { $0.keyboards } == [["040C:0000040C"], ["0407:00000407", "0407:00010407"], ["0409:00000409"]])
        #expect(
            try firstLogonCommands(setup).contains(
                Self.step(
                    Self.languageList(
                        "$l = New-WinUserLanguageList 'fr-FR'", "$l.Add('de-DE')", "$l.Add('en-US')",
                        "foreach ($x in $l) { $x.InputMethodTips.Clear() }",
                        "$l[0].InputMethodTips.Add('040C:0000040C')", "$l[1].InputMethodTips.Add('0407:00000407')",
                        "$l[1].InputMethodTips.Add('0407:00010407')", "$l[2].InputMethodTips.Add('0409:00000409')",
                        "Set-WinUserLanguageList $l -Force",
                        "Set-WinDefaultInputMethodOverride -InputTip '0407:00000407'"),
                    "keyboards")))
    }

    // Before the region and Secure Boot's servicing, and within a command line's 1024 characters with eight languages,
    // with what records its failure.
    @Test func setsTheLanguageListWithinACommandLine() throws {
        var setup = Self.pro
        setup.keyboards = ["085F", "0850", "281A", "201A", "085D", "0443", "042C", "0409"].map { "\($0):00000409" }
        let commands = try firstLogonCommands(setup)
        let index = try #require(commands.firstIndex { $0.contains("Set-WinUserLanguageList") })
        #expect(commands[index + 1] == Self.step(Self.region("en-US"), "region"))
        #expect(commands[index + 2].contains("reg.exe add HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecureBoot"))
        #expect(setup.languageList.count == 8)
        #expect(commands.allSatisfy { $0.count <= 1024 }, "\(commands.map(\.count).max() ?? 0)")
    }

    // Windows runs each command whatever the one before returned: every one but the shutdown names its step in the
    // record when it fails, in the first logon's order, and the shutdown runs only while the record is not there.
    @Test func everyStepRecordsItsFailureAndHoldsTheShutdownBack() throws {
        let commands = try firstLogonCommands(Self.pro)
        let named = try commands.dropLast().map { command in
            try #require(command.firstMatch(of: /\(echo ([a-z-]+)\)>>"C:\\Windows\\Setup\\osmates-first-logon\.txt"$/))
                .output.1
        }
        #expect(
            named.map(String.init) == [
                "boot-manager", "boot-manager", "power", "power", "password", "viogpudo", "netkvm", "viofs", "winfsp",
                "virtiofs", "virtiofs", "shares-service", "shares-service", "shares-service", "shares-service",
                "shares-service", "agent", "display", "keyboards", "region", "secure-boot",
            ])
        #expect(named.allSatisfy { WindowsFirstLogonStep(rawValue: String($0)) != nil })
        #expect(commands.dropLast().allSatisfy { $0.hasPrefix("cmd.exe /v:on /c ") })
        #expect(commands.last == Self.shutdown)
        #expect(commands.count { $0.contains("shutdown.exe") } == 1)
    }

    // Delayed expansion would take a `!` of a command's own as the start of a variable.
    @Test(arguments: [false, true]) func noCommandHasAnExclamationMarkOfItsOwn(upgrades: Bool) throws {
        var setup = Self.pro
        setup.upgradeKey = upgrades ? "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2" : nil
        setup.keyboards = ["040C:0000040C", "0407:00000407"]
        for command in try firstLogonCommands(setup) {
            #expect(
                !command.replacing("!errorlevel!", with: "").replacing("!rc!", with: "").contains("!"), "\(command)")
        }
    }

    // Each driver of the set has a step of its own, whose name is its folder's.
    @Test func namesEachDriverByItsFolder() {
        for driver in WindowsDriverSet.current.drivers {
            #expect(WindowsFirstLogonStep(driver: driver).rawValue == driver.folder)
        }
    }

    // The agent reads the record as LocalSystem with the system's cmd.exe; the first line that names a step counts,
    // and the guest's other lines are left out.
    @Test func readsTheFirstFailedStepFromTheRecord() {
        #expect(
            WindowsFirstLogon.readsTheRecord.arguments == [
                "C:\\Windows\\System32\\cmd.exe", "/c", "if", "exist", Self.record, "type", Self.record,
            ])
        #expect(WindowsFirstLogon.readsTheRecord.environment == WindowsGuestTool.environment)
        #expect(WindowsFirstLogon.failedStep(in: Data()) == nil)
        #expect(WindowsFirstLogon.failedStep(in: Data("viofs\r\nagent\r\n".utf8)) == .viofs)
        #expect(WindowsFirstLogon.failedStep(in: Data("ECHO is on.\r\n  display \r\n".utf8)) == .display)
        #expect(WindowsFirstLogon.failedStep(in: Data("viofs.inf\r\nrm -rf\r\n".utf8)) == nil)
        #expect(WindowsFirstLogonStep.allCases.allSatisfy { !$0.task.isEmpty })
    }

    // Byte for byte as the fixtures, so the answer disc and the suite's base stay as they are (ADR-0114).
    @Test(arguments: ["pro", "education"]) func rendersTheDriverSetAsBefore(_ fixture: String) throws {
        var setup = Self.pro
        let answers: WindowsAnswerFile
        if fixture == "education" {
            setup.edition = "Education"
            setup.upgradeKey = "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2"
            answers = WindowsAnswerFile(
                computerName: "WINBASE", user: "osmates", password: "secret", scale: 1, setup: setup)
        } else {
            answers = self.answers
        }
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/WindowsAnswerFile/\(fixture)", withExtension: "xml"))
        #expect(Data(answers.text.utf8) == (try Data(contentsOf: url)))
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
