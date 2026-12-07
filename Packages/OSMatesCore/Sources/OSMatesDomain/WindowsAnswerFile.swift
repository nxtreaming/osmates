import Foundation

// Windows 11 as OSMates installs it from the user's installation media (ADR-0024).
public enum WindowsInstallation {
    public static let catalogID = "windows"
    // What Windows 11 asks of a PC.
    public static let minimumCPUCount = 2
    public static let minimumMemorySize: UInt64 = 4 << 30
    public static let minimumDiskSize: UInt64 = 64 << 30
    // Windows 11 24H2's, the oldest OSMates installs (ADR-0115).
    public static let minimumBuild = 26100
    // A NetBIOS computer name has 15 characters at most, and other things than digits.
    public static let maximumNameLength = 15

    // What the answer disc takes from the media to boot Setup: the boot manager, its BCD, fonts and resources, the
    // RAM disk's SDI and Windows PE. Setup installs from the media's own disc (ADR-0051).
    public static let setupFiles = ["bootmgr.efi", "efi", "boot", "sources/boot.wim"]
    // Microsoft's El Torito image whose loader asks for no key, for media mastered from the image's files.
    public static let setupBootImage = "efi/microsoft/boot/efisys_noprompt.bin"
    // The answer disc's drive, the engine's first optical one: the fourth root hub port, 3 counted from 0, of the USB
    // controller at PCI device 1.
    public static let setup = UEFIBootOption(
        description: "Windows Setup", device: [.pciRoot(0), .pci(device: 1, function: 0), .usb(port: 3, interface: 0)])
    public static let setupOption: UInt16 = 0x0080

    public enum SetupStart: Equatable, Sendable {
        case started
        case failed(String)
    }

    // How the firmware's boot of `setup` went, from its console: nil until it says. The guest writes the console, so a
    // status is kept only when it reads like EDK2's.
    public static func setupStart(in console: String) -> SetupStart? {
        let option = "Boot\(String(format: "%04X", setupOption)) \"\(setup.description)\""
        var start: SetupStart?
        for line in console.split(whereSeparator: \.isNewline) {
            if line.contains("BdsDxe: failed to load \(option)") || line.contains("BdsDxe: failed to start \(option)") {
                let status =
                    line.split(separator: ": ").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let readable = status.count <= 40 && status.allSatisfy { $0.isLetter || $0 == " " }
                return .failed(readable ? status : "")
            }
            if line.contains("BdsDxe: starting \(option)") {
                start = .started
            }
        }
        return start
    }
}

// A driver for one of the engine's virtio devices in Windows 11 on Arm, from the virtio-win project: Red Hat builds
// it and Microsoft signs it. The app carries its files (ThirdParty/virtio-win, in `WindowsDrivers` of its
// resources), and a Windows machine's answer disc gets them in a folder of the driver's name.
public struct WindowsDriver: Hashable, Sendable {
    public var folder: String
    // The setup information file, which `pnputil` installs.
    public var setupFile: String
    // Each file's name and SHA-256.
    public var files: [String: String]

    // The virtio GPU's display driver (ADR-0030).
    public static let display = WindowsDriver(
        folder: "viogpudo", setupFile: "viogpudo.inf",
        files: [
            "viogpudo.inf": "849cfefa9364b4a3e80dd44ce898e3b4766af5c4a475ea0a95ddb4c9f1cb2e4b",
            "viogpudo.cat": "15a9b4664470602ab20efe1d665dc98d5fe0337e32038bc51369ecc0ca4826d2",
            "viogpudo.sys": "78bf0afc614a19c365a050e96e0d0274def2ac860e842cc0964795bf431a14b7",
        ])
    // NetKVM, the virtio network device's driver, with `netkvmp.exe`, which its setup file copies (ADR-0042).
    public static let network = WindowsDriver(
        folder: "netkvm", setupFile: "netkvm.inf",
        files: [
            "netkvm.inf": "4b56c2e399c5b1943a1e8bae5b4907ca06ebc76053df5cfdc628bcf68fa371fd",
            "netkvm.cat": "c5fa8b6790e9c0dac8fd8848c617292230ecaba29a03cf1ad25bdf243970a722",
            "netkvm.sys": "118e6c7cad6f09b406f2b58dc9592ccbe1e803e751e5577b66ac180dbeacaabb",
            "netkvmp.exe": "6abd66a785e0edd00ce91c09b207d3e67f5567d32cadd44c7d3363a9b1381a37",
        ])
    // viofs, the virtio file system device's driver, with virtiofs.exe, the service that mounts the shares through
    // WinFsp and which the setup file does not install (ADR-0043).
    public static let fileSystem = WindowsDriver(
        folder: "viofs", setupFile: "viofs.inf",
        files: [
            "viofs.inf": "9b646634cf37a6b1cd38fc8d8267e9a82a1120878336e3da035440499f1de023",
            "viofs.cat": "92be34e83b6316927f6607a8b4b34318182e4d4bc4c4926a537bb17e4e6034ec",
            "viofs.sys": "41fdaad7f69f2fd62be0fd150ea67d0668a6159c22d13c4878805e486ff01377",
            "virtiofs.exe": "48310721b46bd58a14c91ecb2b4100bebc9ee3ef1cdf4f2b9157a4a37a6443d7",
        ])
    public static let all = [display, network, fileSystem]
}

// WinFsp's installer, unchanged, which virtiofs.exe runs on: OSMates hands it on under WinFsp's exception for free
// software (ADR-0043). The app carries it in ThirdParty/winfsp and `WindowsDrivers/winfsp`, with its license.
public struct WindowsInstaller: Hashable, Sendable {
    public var folder: String
    public var installer: String
    // Each file's name and SHA-256.
    public var files: [String: String]

    public static let winFsp = WindowsInstaller(
        folder: "winfsp", installer: "winfsp-2.1.25156.msi",
        files: [
            "winfsp-2.1.25156.msi": "073a70e00f77423e34bed98b86e600def93393ba5822204fac57a29324db9f7a",
            "License.txt": "68ae2fa9d8e6110ebdc9a236beecf118e279f8a26530daf09c9e682c231f7879",
        ])
}

// The answer file Windows Setup takes from a disc: settings of Microsoft's Unattended Windows Setup Reference only,
// none of which passes over a hardware requirement. It installs to the first disk, keeps device encryption from turning
// itself on, whose key protects nothing on a local account (ADR-0118), and creates one administrator. At
// that account's first logon it sets the boot manager up, turns hibernation off, sets the account's password never to
// expire, installs the drivers of the virtio GPU, network device and file system, WinFsp and the shares' service, and
// the guest agent from the disc it is on, has Windows show the GPU's display alone at the machine's scale, gives the
// account the chosen keyboards alone and the region's format, and shuts the machine down once every step passed, which
// is how the host knows Setup is done (ADR-0072). Setup runs without a network, so Windows binds the network driver at
// the next start. It sets the time zone in specialize and oobeSystem, from when on Windows reads the real-time clock in
// it (ADR-0065). The image, its language, the region, the keyboards and the zone are the setup's; Microsoft's setup key
// installs the image unactivated unless the person's product key does, and an edition the image is not of comes from
// the first logon's upgrade with its setup key, which activates nothing either (ADR-0115).
public struct WindowsAnswerFile: Hashable, Sendable {
    public static let fileName = "autounattend.xml"
    public static let volumeName = "UNATTEND"
    public static let agentFileName = "osmates-agent.exe"

    public var computerName: String
    public var user: String
    public var password: String
    // The display's scale, which the account takes from its next sign-in on (ADR-0044).
    public var scale: Int
    public var setup: WindowsSetup
    public var productKey: String?

    public init(
        computerName: String, user: String, password: String, scale: Int, setup: WindowsSetup,
        productKey: String? = nil
    ) {
        self.computerName = computerName
        self.user = user
        self.password = password
        self.scale = scale
        self.setup = setup
        self.productKey = productKey
    }

    public var text: String {
        let password = "<Password><Value>\(Self.escaped(password))</Value><PlainText>true</PlainText></Password>"
        let user = Self.escaped(user)
        let language = Self.escaped(setup.language)
        // The language for non-Unicode programs follows the display language.
        let locales = """
            <InputLocale>\(Self.escaped(setup.keyboards.joined(separator: ";")))</InputLocale>
            <SystemLocale>\(language)</SystemLocale>
            <UILanguage>\(language)</UILanguage>
            <UserLocale>\(Self.escaped(setup.region))</UserLocale>
            """
        let key = productKey ?? setup.setupKey ?? ""
        let timeZone = Self.escaped(setup.timeZone)
        let activation = productKey.map { "\n<ProductKey>\(Self.escaped($0))</ProductKey>" } ?? ""
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <settings pass="windowsPE">
            \(Self.component("Microsoft-Windows-International-Core-WinPE"))
            <SetupUILanguage><UILanguage>\(language)</UILanguage></SetupUILanguage>
            \(locales)
            </component>
            \(Self.component("Microsoft-Windows-Setup"))
            <DiskConfiguration>
            <Disk wcm:action="add">
            <DiskID>0</DiskID>
            <WillWipeDisk>true</WillWipeDisk>
            <CreatePartitions>
            <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>260</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
            </CreatePartitions>
            <ModifyPartitions>
            <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
            <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
            </ModifyPartitions>
            </Disk>
            </DiskConfiguration>
            <ImageInstall>
            <OSImage>
            <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
            <InstallFrom>
            <MetaData wcm:action="add"><Key>/IMAGE/INDEX</Key><Value>\(setup.imageIndex)</Value></MetaData>
            </InstallFrom>
            </OSImage>
            </ImageInstall>
            <UserData>
            <AcceptEula>true</AcceptEula>
            <ProductKey><Key>\(Self.escaped(key))</Key><WillShowUI>OnError</WillShowUI></ProductKey>
            </UserData>
            </component>
            </settings>
            <settings pass="specialize">
            \(Self.component("Microsoft-Windows-Shell-Setup"))
            <ComputerName>\(Self.escaped(computerName))</ComputerName>\(activation)
            <TimeZone>\(timeZone)</TimeZone>
            </component>
            \(Self.component("Microsoft-Windows-SecureStartup-FilterDriver"))
            <PreventDeviceEncryption>true</PreventDeviceEncryption>
            </component>
            </settings>
            <settings pass="oobeSystem">
            \(Self.component("Microsoft-Windows-International-Core"))
            \(locales)
            </component>
            \(Self.component("Microsoft-Windows-Shell-Setup"))
            <OOBE>
            <HideEULAPage>true</HideEULAPage>
            <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
            <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
            <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
            <ProtectYourPC>3</ProtectYourPC>
            </OOBE>
            <UserAccounts>
            <LocalAccounts>
            <LocalAccount wcm:action="add">
            <Name>\(user)</Name>
            <Group>Administrators</Group>
            \(password)
            </LocalAccount>
            </LocalAccounts>
            </UserAccounts>
            <AutoLogon>
            <Enabled>true</Enabled>
            <Username>\(user)</Username>
            \(password)
            <LogonCount>1</LogonCount>
            </AutoLogon>
            <FirstLogonCommands>
            \(firstLogonCommands)
            </FirstLogonCommands>
            <TimeZone>\(timeZone)</TimeZone>
            </component>
            </settings>
            </unattend>

            """
    }

    // The set's steps from this disc, in their order, by the names the first logon has always used (ADR-0114).
    static func installation(of step: WindowsDriverStep) -> [String] {
        switch step {
        case .driver(let driver):
            let path = "\(driver.folder)\\\(driver.setupFile)"
            // Adds it to the driver store, and installs it on its device if the machine has one.
            return [
                WindowsFirstLogon.command(
                    onItsDisc: path, "pnputil.exe /add-driver %d:\\\(path) /install", of: .init(driver: driver))
            ]
        case .installer(let installer):
            let path = "\(installer.folder)\\\(installer.installer)"
            // Quietly, without a restart: the first logon shuts the machine down itself.
            return [
                WindowsFirstLogon.command(
                    onItsDisc: path, "start \"\" /wait msiexec.exe /i %d:\\\(path) /qn /norestart", of: .winFsp)
            ]
        case .serviceProgram:
            let folder = ShareServiceSettings.programFolder
            let source = "\(WindowsDriver.fileSystem.folder)\\\(ShareServiceSettings.programName)"
            return [
                WindowsFirstLogon.command("if not exist \"\(folder)\" mkdir \"\(folder)\"", of: .sharesProgram),
                WindowsFirstLogon.command(
                    onItsDisc: source, "copy /y %d:\\\(source) \"\(ShareServiceSettings.program)\"",
                    of: .sharesProgram),
            ]
        case .serviceSettings(let service):
            let lines =
                service.registryArguments.map { (["reg.exe"] + $0).joined(separator: " ") } + [
                    powerShell(ShareServiceSettings.mountPointStatements),
                    commandLine(["sc.exe"] + service.serviceArguments(creating: true)),
                    commandLine(["sc.exe"] + service.failureArguments),
                ]
            return lines.map { WindowsFirstLogon.command($0, of: .sharesService) }
        }
    }

    // sc.exe takes its binPath with its quotes escaped, and a display name in quotes.
    private static func commandLine(_ arguments: [String]) -> String {
        arguments.map { argument in
            if argument.hasPrefix("\"") { return "\"\\\"" + argument.dropFirst().dropLast() + "\\\"\"" }
            return argument.contains(" ") ? "\"\(argument)\"" : argument
        }.joined(separator: " ")
    }

    // Microsoft's value for IT-managed PCs, which asks for every step of the 2023 certificate servicing (ADR-0051).
    static let secureBootServicing =
        "reg.exe add HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecureBoot /v AvailableUpdates /t REG_DWORD /d 0x5944 /f"

    // Windows Setup's LocalAccount has no setting for it, and a local password otherwise expires after 42 days.
    var passwordNeverExpires: String {
        let name = user.replacing("'", with: "''")
        return Self.powerShell(["Set-LocalUser -Name '\(name)' -PasswordNeverExpires $true"])
    }

    // The GPU's display beside the firmware's framebuffer, which Windows would otherwise keep as a monitor too.
    var showDisplay: String {
        WindowsFirstLogon.command(
            onItsDisc: Self.agentFileName, "%d:\\\(Self.agentFileName) display --scale \(scale)", of: .display)
    }

    static let installAgent = WindowsFirstLogon.command(
        onItsDisc: agentFileName, "%d:\\\(agentFileName) install", of: .agent)

    // Windows adds the region's default input profile at the first logon, so the list is set to the chosen keyboards.
    var setsTheLanguageList: String {
        let list = setup.languageList
        var script =
            ["$l = New-WinUserLanguageList '\(list[0].tag)'"] + list.dropFirst().map { "$l.Add('\($0.tag)')" }
            + ["foreach ($x in $l) { $x.InputMethodTips.Clear() }"]
            + list.enumerated().flatMap { index, language in
                language.keyboards.map { "$l[\(index)].InputMethodTips.Add('\($0)')" }
            } + ["Set-WinUserLanguageList $l -Force"]
        // The list's first keyboard is the default, and grouping by language can put another ahead of InputLocale's.
        if let first = setup.keyboards.first, first != list.flatMap({ $0.keyboards }).first {
            script.append("Set-WinDefaultInputMethodOverride -InputTip '\(first)'")
        }
        return Self.powerShell(script)
    }

    // Set-WinUserLanguageList sets the account's format to the display language's, which UserLocale gave the region's,
    // so the region goes back after the list; then the sign-in screen and new accounts take the account's settings.
    var setsTheRegion: String {
        let region = setup.region
        return Self.powerShell([
            "Set-Culture '\(region)'",
            "Set-WinHomeLocation -GeoId ([Globalization.RegionInfo]::new('\(region)').GeoId)",
            "Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true",
        ])
    }

    // An error in any statement ends the script with exit code 1, which fails its step.
    static func powerShell(_ statements: [String]) -> String {
        let script = (["$ErrorActionPreference = 'Stop'"] + statements).joined(separator: "; ")
        return "powershell.exe -NoProfile -NonInteractive -Command \"\(script)\""
    }

    // Microsoft's documented edition upgrade with the edition's setup key, last before the shutdown that ends Setup: it
    // returns in seconds without a network, a restart or a window, and an upgrade that needs a restart completes at the
    // next start (ADR-0115).
    var upgrade: [String] {
        setup.upgradeKey.map { [WindowsFirstLogon.command("changepk.exe /ProductKey \($0)", of: .edition)] } ?? []
    }

    static let bootManagerSettings = [
        "bcdedit.exe /set {globalsettings} highestmode on",
        // A start that fails before the sign-in screen fails over to Windows RE, which Setup leaves on (ADR-0060).
        "bcdedit.exe /set {default} bootstatuspolicy DisplayBootFailures",
    ]

    static let powerSettings = [
        // The power button shuts Windows down instead of hibernating it for Fast Startup, which flushes the shares'
        // volume and would resume their service with a session the host no longer has (ADR-0043).
        "powercfg.exe /hibernate off",
        // On battery Windows does nothing at its critical level: the Mac's own low-battery sleep holds the machine
        // (ADR-0050).
        "powercfg.exe /setdcvalueindex SCHEME_CURRENT SUB_BATTERY BATACTIONCRIT 0",
    ]

    static let bootAndPowerSettings = bootManagerSettings + powerSettings

    // The first logon's settings of the machine itself, which the OSMATES disc's scripts apply too (ADR-0117).
    public static let machineSettings = bootAndPowerSettings + [secureBootServicing]

    // Each command records its step when it fails, and the shutdown runs only while nothing is recorded (ADR-0072).
    var firstLogonCommandLines: [String] {
        Self.bootManagerSettings.map { WindowsFirstLogon.command($0, of: .bootManager) }
            + Self.powerSettings.map { WindowsFirstLogon.command($0, of: .power) }
            + [WindowsFirstLogon.command(passwordNeverExpires, of: .password)]
            + WindowsDriverSet.current.steps.flatMap(Self.installation(of:))
            + [
                Self.installAgent, showDisplay, WindowsFirstLogon.command(setsTheLanguageList, of: .keyboards),
                WindowsFirstLogon.command(setsTheRegion, of: .region),
                WindowsFirstLogon.command(Self.secureBootServicing, of: .secureBoot),
            ] + upgrade + [WindowsFirstLogon.shutdown]
    }

    var firstLogonCommands: String {
        firstLogonCommandLines.enumerated().map { index, command in
            """
            <SynchronousCommand wcm:action="add">
            <Order>\(index + 1)</Order>
            <CommandLine>\(Self.escaped(command))</CommandLine>
            </SynchronousCommand>
            """
        }.joined(separator: "\n")
    }

    private static func component(_ name: String) -> String {
        "<component name=\"\(name)\" processorArchitecture=\"arm64\" publicKeyToken=\"31bf3856ad364e35\" "
            + "language=\"neutral\" versionScope=\"nonSxS\">"
    }

    private static func escaped(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
            .replacing("\"", with: "&quot;").replacing("'", with: "&apos;")
    }
}
