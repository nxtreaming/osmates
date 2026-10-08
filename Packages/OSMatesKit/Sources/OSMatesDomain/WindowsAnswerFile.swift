import Foundation

// Windows 11 as OSMates installs it from the user's installation media (ADR-0024).
public enum WindowsInstallation {
    public static let catalogID = "windows"
    // What Windows 11 asks of a PC.
    public static let minimumCPUCount = 2
    public static let minimumMemorySize: UInt64 = 4 << 30
    public static let minimumDiskSize: UInt64 = 64 << 30
    // A NetBIOS computer name has 15 characters at most, and other things than digits.
    public static let maximumNameLength = 15
}

// The virtio GPU's display driver for Windows 11 on Arm, from the virtio-win project: Red Hat builds it and Microsoft
// signs it. The app carries its three files (ThirdParty/virtio-win), and a Windows machine's answer disc gets them
// in this folder (ADR-0030).
public enum WindowsDisplayDriver {
    public static let folder = "viogpudo"
    public static let files = [
        "viogpudo.inf": "849cfefa9364b4a3e80dd44ce898e3b4766af5c4a475ea0a95ddb4c9f1cb2e4b",
        "viogpudo.cat": "15a9b4664470602ab20efe1d665dc98d5fe0337e32038bc51369ecc0ca4826d2",
        "viogpudo.sys": "78bf0afc614a19c365a050e96e0d0274def2ac860e842cc0964795bf431a14b7",
    ]
    static let setupFile = "\(folder)\\viogpudo.inf"
}

// The answer file Windows Setup takes from a disc: settings of Microsoft's Unattended Windows Setup Reference only,
// none of which passes over a hardware requirement. It installs to the first disk and creates one administrator. At
// that account's first logon it sets the boot manager up, installs the virtio GPU's driver and the guest agent from
// the disc it is on, has Windows show the GPU's display alone, and shuts the machine down, which is how the host
// knows Setup is done.
public struct WindowsAnswerFile: Hashable, Sendable {
    public static let fileName = "autounattend.xml"
    public static let volumeName = "UNATTEND"
    public static let agentFileName = "osmates-agent.exe"
    // The edition, and the key Microsoft publishes for installing it without activating it.
    static let edition = "Windows 11 Pro"
    static let setupKey = "W269N-WFGWX-YVC9B-4J6C9-T83GX"
    static let locale = "en-US"

    public var computerName: String
    public var user: String
    public var password: String

    public init(computerName: String, user: String, password: String) {
        self.computerName = computerName
        self.user = user
        self.password = password
    }

    public var text: String {
        let password = "<Password><Value>\(Self.escaped(password))</Value><PlainText>true</PlainText></Password>"
        let user = Self.escaped(user)
        let locales = """
            <InputLocale>\(Self.locale)</InputLocale>
            <SystemLocale>\(Self.locale)</SystemLocale>
            <UILanguage>\(Self.locale)</UILanguage>
            <UserLocale>\(Self.locale)</UserLocale>
            """
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <settings pass="windowsPE">
            \(Self.component("Microsoft-Windows-International-Core-WinPE"))
            <SetupUILanguage><UILanguage>\(Self.locale)</UILanguage></SetupUILanguage>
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
            <MetaData wcm:action="add"><Key>/IMAGE/NAME</Key><Value>\(Self.edition)</Value></MetaData>
            </InstallFrom>
            </OSImage>
            </ImageInstall>
            <UserData>
            <AcceptEula>true</AcceptEula>
            <ProductKey><Key>\(Self.setupKey)</Key><WillShowUI>OnError</WillShowUI></ProductKey>
            </UserData>
            </component>
            </settings>
            <settings pass="specialize">
            \(Self.component("Microsoft-Windows-Shell-Setup"))
            <ComputerName>\(Self.escaped(computerName))</ComputerName>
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
            <SynchronousCommand wcm:action="add">
            <Order>1</Order>
            <CommandLine>bcdedit.exe /set {globalsettings} highestmode on</CommandLine>
            </SynchronousCommand>
            <SynchronousCommand wcm:action="add">
            <Order>2</Order>
            <CommandLine>bcdedit.exe /set {default} bootstatuspolicy IgnoreAllFailures</CommandLine>
            </SynchronousCommand>
            <SynchronousCommand wcm:action="add">
            <Order>3</Order>
            <CommandLine>bcdedit.exe /set {default} recoveryenabled Off</CommandLine>
            </SynchronousCommand>
            <SynchronousCommand wcm:action="add">
            <Order>4</Order>
            <CommandLine>\(Self.installDisplayDriver)</CommandLine>
            </SynchronousCommand>
            <SynchronousCommand wcm:action="add">
            <Order>5</Order>
            <CommandLine>\(Self.installAgent)</CommandLine>
            </SynchronousCommand>
            <SynchronousCommand wcm:action="add">
            <Order>6</Order>
            <CommandLine>\(Self.showDisplay)</CommandLine>
            </SynchronousCommand>
            <SynchronousCommand wcm:action="add">
            <Order>7</Order>
            <CommandLine>shutdown.exe /s /t 0</CommandLine>
            </SynchronousCommand>
            </FirstLogonCommands>
            <TimeZone>UTC</TimeZone>
            </component>
            </settings>
            </unattend>

            """
    }

    // Setup gives the disc a drive letter of its own choosing, so a command looks for its file on every one.
    private static func onItsDisc(_ file: String, _ command: String) -> String {
        "cmd.exe /c for %d in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do @if exist %d:\\\(file) \(command)"
    }

    static let installDisplayDriver = onItsDisc(
        WindowsDisplayDriver.setupFile, "pnputil.exe /add-driver %d:\\\(WindowsDisplayDriver.setupFile) /install")
    static let installAgent = onItsDisc(agentFileName, "%d:\\\(agentFileName) install")
    // The GPU's display beside the firmware's framebuffer, which Windows would otherwise keep as a monitor too.
    static let showDisplay = onItsDisc(agentFileName, "%d:\\\(agentFileName) display")

    private static func component(_ name: String) -> String {
        "<component name=\"\(name)\" processorArchitecture=\"arm64\" publicKeyToken=\"31bf3856ad364e35\" "
            + "language=\"neutral\" versionScope=\"nonSxS\">"
    }

    private static func escaped(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
            .replacing("\"", with: "&quot;").replacing("'", with: "&apos;")
    }
}
