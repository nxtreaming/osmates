import CryptoKit
import Foundation

// What the first logon installs, in its order: the virtio GPU's, network device's and file system's drivers, WinFsp
// and the shares' service. A Windows machine whose record names another set gets this one at a cold start, after a
// snapshot (ADR-0114).
public struct WindowsDriverSet: Hashable, Sendable {
    public var name: String
    public var drivers: [WindowsDriver]
    public var installer: WindowsInstaller
    public var service: ShareServiceSettings

    public init(name: String, drivers: [WindowsDriver], installer: WindowsInstaller, service: ShareServiceSettings) {
        self.name = name
        self.drivers = drivers
        self.installer = installer
        self.service = service
    }

    public static let current = WindowsDriverSet(
        name: "virtio-win 0.1.302 and WinFsp 2.1", drivers: WindowsDriver.all, installer: .winFsp,
        service: .standard)

    public var steps: [WindowsDriverStep] {
        drivers.map(WindowsDriverStep.driver) + [.installer(installer), .serviceProgram, .serviceSettings(service)]
    }

    public var id: String {
        let files =
            drivers.flatMap { driver in driver.files.map { "\(driver.folder)/\($0.key) \($0.value)" } }
            + installer.files.map { "\(installer.folder)/\($0.key) \($0.value)" }
        let lines = (files + service.lines).sorted()
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        return String(digest.hexText.prefix(16))
    }

    // Answers `undone` when a revert took this set away: only `vm start --install-drivers` brings it back.
    public func isDue(record: WindowsDriverRecord?, undone: String?, forced: Bool, basicDisplay: Bool) -> Bool {
        guard !basicDisplay else { return false }
        return forced || (record?.set != id && undone != id)
    }

    // Only Administrators, SYSTEM and TrustedInstaller write under Program Files.
    public var stagingFolder: String { "\(ShareServiceSettings.programFolder)\\Drivers\\\(id)" }
    public static let stagingParent = "\(ShareServiceSettings.programFolder)\\Drivers"

    public func stagedFolder(_ folder: String) -> String { "\(stagingFolder)\\\(folder)" }

    public var files: [WindowsDriverFile] {
        let folders = drivers.map { ($0.folder, $0.files) } + [(installer.folder, installer.files)]
        return folders.flatMap { folder, files in
            files.sorted { $0.key < $1.key }.map { WindowsDriverFile(folder: folder, name: $0.key, sha256: $0.value) }
        }
    }

    public var folders: [String] { drivers.map(\.folder) + [installer.folder] }
}

public struct WindowsDriverFile: Hashable, Sendable, CustomStringConvertible {
    public var folder: String
    public var name: String
    public var sha256: String

    public init(folder: String, name: String, sha256: String) {
        self.folder = folder
        self.name = name
        self.sha256 = sha256
    }

    public var description: String { "\(folder)/\(name)" }
}

public enum WindowsDriverStep: Hashable, Sendable {
    case driver(WindowsDriver)
    case installer(WindowsInstaller)
    // virtiofs.exe beside the agent.
    case serviceProgram
    // Its registry values and mount point, its service and the service's failure actions.
    case serviceSettings(ShareServiceSettings)
}

// The shares' service as upstream sets it up: started with Windows, it waits for the device itself; a trigger's argument
// stops it. Names that differ only in case are one, the file system calls itself NTFS, and its drive is the Mount
// Manager's, which Run as administrator needs. It is restarted as the agent's service is: virtiofs.exe ends when a
// program flushes its volume (ADR-0043).
public struct ShareServiceSettings: Hashable, Sendable {
    public struct RegistryValue: Hashable, Sendable {
        public var name: String
        public var type: String
        public var data: String
    }

    public var name: String
    public var displayName: String
    public var dependency: String
    public var registryKey: String
    public var registryValues: [RegistryValue]
    // sc.exe's reset period in seconds and its actions.
    public var failureReset: Int
    public var failureActions: String

    public static let programFolder = "C:\\Program Files\\OSMates"
    public static let programName = "virtiofs.exe"
    public static var program: String { "\(programFolder)\\\(programName)" }

    public static let standard = ShareServiceSettings(
        name: "VirtioFsSvc", displayName: "VirtIO-FS Service", dependency: "VirtioFsDrv",
        registryKey: "HKLM\\Software\\VirtIO-FS",
        registryValues: [
            RegistryValue(name: "CaseInsensitive", type: "REG_DWORD", data: "1"),
            RegistryValue(name: "FileSystemName", type: "REG_SZ", data: "NTFS"),
        ],
        failureReset: 86400, failureActions: "restart/5000/restart/5000/restart/5000")

    // Quoted inside, so that Windows does not look for C:\Program.exe.
    public static var binaryPath: String { "\"\(program)\"" }

    // What the set's id takes of the settings.
    var lines: [String] {
        registryValues.map { "registry \(registryKey) \($0.name) \($0.type) \($0.data)" } + [
            "mount point \(Self.mountPointStatements.joined(separator: "; "))",
            "service \(name) \(Self.binaryPath) auto \(dependency) \(displayName)",
            "failure \(name) \(failureReset) \(failureActions)",
        ]
    }

    // reg.exe add's arguments for each value.
    public var registryArguments: [[String]] {
        registryValues.map { ["add", registryKey, "/v", $0.name, "/t", $0.type, "/d", $0.data, "/f"] }
    }

    // The first logon's cmd.exe holds it in double quotes and drops carets under /v:on, so neither is in it.
    public static let mountPointStatements = [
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

    // sc.exe's create or config arguments, which take the same settings.
    public func serviceArguments(creating: Bool) -> [String] {
        [
            creating ? "create" : "config", name, "binPath=", Self.binaryPath, "start=", "auto", "depend=", dependency,
            "DisplayName=", displayName,
        ]
    }

    public var failureArguments: [String] {
        ["failure", name, "reset=", String(failureReset), "actions=", failureActions]
    }
}

// Microsoft's tools by their full path, with the system's folders for SystemRoot, windir and PATH: as LocalSystem a
// bare name searches PATH first, which a folder Users can write would turn into their program (ADR-0114).
public enum WindowsGuestTool: String, CaseIterable, Sendable {
    case cmd = "cmd.exe"
    case pnputil = "pnputil.exe"
    case msiexec = "msiexec.exe"
    case sc = "sc.exe"
    case reg = "reg.exe"
    case tar = "tar.exe"
    case powerShell = "WindowsPowerShell\\v1.0\\powershell.exe"

    public static let windowsFolder = "C:\\Windows"
    public static let systemFolder = "\(windowsFolder)\\System32"
    public static let environment = ["SystemRoot": windowsFolder, "windir": windowsFolder, "PATH": systemFolder]
    public static let timeout = Duration.seconds(5 * 60)

    public var path: String { "\(Self.systemFolder)\\\(rawValue)" }

    public func request(_ arguments: [String]) -> GuestProcessRequest {
        GuestProcessRequest([path] + arguments, environment: Self.environment, timeout: Self.timeout)
    }

    // sc.exe stop and start return once the control is sent: these wait for the state, 30 seconds at most, and exit 1
    // with the reason. A missing service is stopped already.
    public static func stopService(_ name: String) -> GuestProcessRequest {
        serviceScript(
            "$s = Get-Service -Name '\(name)' -ErrorAction SilentlyContinue; if ($null -eq $s) { exit 0 }; "
                + "if ($s.Status -ne 'Stopped') { $s.Stop(); $s.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30)) }"
        )
    }

    // Run while the service is stopped, so the shares' own letter counts as free.
    public static let setSharesMountPoint = serviceScript(
        ShareServiceSettings.mountPointStatements.joined(separator: "; "))

    public static func startService(_ name: String) -> GuestProcessRequest {
        serviceScript(
            "$s = Get-Service -Name '\(name)'; "
                + "if ($s.Status -ne 'Running') { $s.Start(); $s.WaitForStatus('Running', [TimeSpan]::FromSeconds(30)) }"
        )
    }

    // The reason goes out as UTF-8 bytes: Windows PowerShell writes text in the console's OEM code page.
    private static func serviceScript(_ body: String) -> GuestProcessRequest {
        let script =
            "$ErrorActionPreference = 'Stop'; try { \(body); exit 0 } catch { "
            + "$b = [Text.Encoding]::UTF8.GetBytes($_.Exception.Message); $o = [Console]::OpenStandardOutput(); "
            + "$o.Write($b, 0, $b.Length); $o.Flush(); exit 1 }"
        return GuestProcessRequest(
            GuestCommand.powerShell(script, program: powerShell.path), environment: environment, timeout: timeout)
    }
}

// What a machine's config.json and its snapshots record of the set it got: numbers and fixed names only. A machine
// without one has an unknown set (ADR-0114).
public struct WindowsDriverRecord: Codable, Hashable, Sendable {
    public var set: String
    public var name: String
    public var date: Date
    // The snapshot taken before; none for a set Setup installed.
    public var snapshot: UUID?
    public var snapshotName: String?
    // Each step's result; none for a set Setup installed.
    public var results: [WindowsDriverResult]

    public init(
        set: String, name: String, date: Date = .now, snapshot: UUID? = nil, snapshotName: String? = nil,
        results: [WindowsDriverResult] = []
    ) {
        self.set = set
        self.name = name
        // config.json keeps whole seconds.
        self.date = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        self.snapshot = snapshot
        self.snapshotName = snapshotName
        self.results = results
    }

    public static func setup(of set: WindowsDriverSet = .current, at date: Date = .now) -> WindowsDriverRecord {
        WindowsDriverRecord(set: set.id, name: set.name, date: date)
    }

    public init(_ report: WindowsDriverReport, at date: Date = .now) {
        self.init(
            set: report.set, name: report.name, date: date, snapshot: report.snapshot,
            snapshotName: report.snapshotName, results: report.results.map(\.withoutOutput))
    }

    public var isSetup: Bool { snapshot == nil && results.isEmpty }
}

// One step's result: what OSMates made of the tool's exit code (ADR-0114).
public struct WindowsDriverResult: Codable, Hashable, Sendable {
    public enum Item: String, Codable, Hashable, Sendable, CaseIterable {
        case viogpudo, netkvm, viofs, winFsp, virtiofs, service

        public var spoken: String {
            switch self {
            case .viogpudo, .netkvm, .viofs: rawValue
            case .winFsp: "WinFsp"
            case .virtiofs: "virtiofs.exe"
            case .service: "VirtIO-FS service"
            }
        }

        public init?(driver: WindowsDriver) {
            self.init(rawValue: driver.folder)
        }
    }

    public enum Outcome: String, Codable, Hashable, Sendable, CaseIterable {
        // pnputil installed it on its device; the device already had it or a newer one, or virtiofs.exe was the set's
        // already; the run has no device for it and the store keeps it; Windows finishes at its next restart.
        case installed, kept, staged, installedAtRestart
        // msiexec, which also keeps a product that has another version.
        case done, doneAtRestart
        case notRun
        // virtiofs.exe was copied over; the service runs.
        case replaced, started
        case failed
    }

    public var item: Item
    public var outcome: Outcome
    public var exitCode: Int32?
    // The start of what a failed tool wrote, the guest's words, in the event only (ADR-0102).
    public var output: String?

    public init(item: Item, outcome: Outcome, exitCode: Int32? = nil, output: String? = nil) {
        self.item = item
        self.outcome = outcome
        self.exitCode = exitCode
        self.output = output
    }

    // Microsoft's pnputil return values, one INF a call: 259 is no device, or a device with this or a better driver.
    public init(item: Item, pnputil exitCode: Int32?, hasDevice: Bool) {
        let outcome: Outcome =
            switch exitCode {
            case 0: .installed
            case 259: hasDevice ? .kept : .staged
            case 3010, 1641: .installedAtRestart
            default: .failed
            }
        self.init(item: item, outcome: outcome, exitCode: exitCode)
    }

    // Windows Installer's: 1618 is another installation under way, which the pass tries again first.
    public init(item: Item = .winFsp, msiexec exitCode: Int32?) {
        let outcome: Outcome =
            switch exitCode {
            case 0: .done
            case 1638: .kept
            case 3010, 1641: .doneAtRestart
            case 1618: .notRun
            default: .failed
            }
        self.init(item: item, outcome: outcome, exitCode: exitCode)
    }

    public var isFailure: Bool { outcome == .failed }

    var withoutOutput: WindowsDriverResult {
        var result = self
        result.output = nil
        return result
    }

    public var spoken: String {
        let what: String =
            switch outcome {
            case .installed: "installed"
            case .kept: "kept"
            case .staged: "staged"
            case .installedAtRestart: "installed once Windows restarts"
            case .done: "done"
            case .doneAtRestart: "done once Windows restarts"
            case .notRun: "not run"
            case .replaced: "replaced"
            case .started: "started"
            case .failed: "failed" + (exitCode.map { " with \($0)" } ?? "")
            }
        return "\(item.spoken) \(what)"
    }
}

extension [WindowsDriverResult] {
    public var spoken: String {
        map(\.spoken).joined(separator: ", ")
    }
}

// What a start asks the worker to install, after which snapshot (ADR-0114).
public struct WindowsDriverPass: Codable, Hashable, Sendable {
    public var set: String
    public var name: String
    public var snapshot: UUID
    public var snapshotName: String

    public init(set: String, name: String, snapshot: UUID, snapshotName: String) {
        self.set = set
        self.name = name
        self.snapshot = snapshot
        self.snapshotName = snapshotName
    }
}

// A pass's end, as its event carries it (ADR-0114).
public struct WindowsDriverReport: Codable, Hashable, Sendable {
    public var set: String
    public var name: String
    public var snapshot: UUID
    public var snapshotName: String
    public var results: [WindowsDriverResult]
    // viogpudo was installed and the GPU did not show within 30 seconds: Windows shows its basic display.
    public var displayDidNotStart: Bool

    public init(_ pass: WindowsDriverPass, results: [WindowsDriverResult], displayDidNotStart: Bool = false) {
        set = pass.set
        name = pass.name
        snapshot = pass.snapshot
        snapshotName = pass.snapshotName
        self.results = results
        self.displayDidNotStart = displayDidNotStart
    }
}
