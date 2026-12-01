import Foundation
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Testing

// ADR-0117: Windows 11 for Arm from another app comes in by its disk and keeps its system UUID. Each test makes
// the other app's machine from a throwaway clone of the Windows suite's base with BitLocker protecting C: and without
// the virtio drivers and the agent, deletes the clone before the import and the import at its end: one guest at a
// time, and the base is only cloned.
enum WindowsImportSettings {
    static let base = IntegrationEnvironment.setting("OSMATES_WINDOWS_BASE")
    static let runsQEMU = IntegrationEnvironment.setting("OSMATES_IMPORT_QEMU") == "1"
}

extension IntegrationTests {
    @Suite(
        .serialized,
        .enabled(
            if: WindowsImportSettings.base != nil, "Set OSMATES_WINDOWS_BASE to the Windows suite's base to clone."))
    struct WindowsImport {
        let environment = IntegrationEnvironment.current
        static let base = WindowsImportSettings.base
        static let qemuImg = URL(filePath: "/opt/homebrew/bin/qemu-img")
        static let moveFolder = #"C:\OSMatesMove"#
        static let probeFolder = #"C:\ProgramData\OSMatesImportProbe"#

        // What Windows says of itself before and after: the system UUID, the license row and BitLocker on C:.
        struct Reading: Codable, Equatable {
            var uuid: String
            var licenseStatus: Int?
            var partialProductKey: String?
            var clientMachineID: String
            // Get-BitLockerVolume's ProtectionStatus: 0 off, 1 on.
            var bitLocker: Int?
            var tpmProtector: Bool
            // Only the probe under QEMU reads it.
            var tpmReady: Bool?

            var identity: [String?] {
                [uuid.uppercased(), licenseStatus.map { String($0) }, partialProductKey, clientMachineID]
            }
        }

        static let readingScript = """
            $f = "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL"; \
            $r = @(Get-CimInstance SoftwareLicensingProduct -Filter $f); \
            $b = Get-BitLockerVolume -MountPoint C: -ErrorAction SilentlyContinue; \
            [pscustomobject]@{uuid=[string](Get-CimInstance Win32_ComputerSystemProduct).UUID;\
            licenseStatus=$r[0].LicenseStatus;partialProductKey=$r[0].PartialProductKey;\
            clientMachineID=(Get-CimInstance SoftwareLicensingService).ClientMachineID;\
            bitLocker=[int]$b.ProtectionStatus;\
            tpmProtector=(@($b.KeyProtector | ? KeyProtectorType -eq 'Tpm').Count -gt 0)} | ConvertTo-Json -Compress
            """

        // The drivers and WinFsp the pass installs, the share service and OSMates' agent, removed by a one-shot task as
        // SYSTEM; then Prepare for OSMates with its key answered, or a plain shutdown. With -Probe, a startup task first
        // records what Windows sees whenever it starts outside OSMates, suspends BitLocker for one start again and shuts
        // down.
        static let moveOutScript = #"""
            param([switch]$Prepare, [switch]$Probe)
            Start-Transcript -Path C:\OSMatesMove\move-out.log -Force
            foreach ($inf in 'viogpudo.inf', 'netkvm.inf', 'viofs.inf') {
              Get-WindowsDriver -Online | Where-Object { (Split-Path $_.OriginalFileName -Leaf) -eq $inf } | ForEach-Object {
                & "$env:SystemRoot\System32\pnputil.exe" /delete-driver $_.Driver /uninstall /force
                "pnputil $inf $($_.Driver): $LASTEXITCODE"
              }
            }
            & sc.exe stop VirtioFsSvc; & sc.exe delete VirtioFsSvc
            $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
            Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'WinFsp*' } |
              ForEach-Object {
                $p = Start-Process msiexec.exe -ArgumentList "/x $($_.PSChildName) /qn /norestart" -Wait -PassThru
                "msiexec $($_.PSChildName): $($p.ExitCode)"
              }
            & sc.exe stop OSMatesAgent; Start-Sleep -Seconds 5; & sc.exe delete OSMatesAgent
            Remove-Item -Recurse -Force "$env:ProgramFiles\OSMates" -ErrorAction SilentlyContinue
            if ($Probe) {
              $a = New-ScheduledTaskAction -Execute 'powershell.exe' `
                -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\OSMatesMove\probe.ps1'
              Register-ScheduledTask -TaskName OSMatesImportProbe -Action $a -Trigger (New-ScheduledTaskTrigger -AtStartup) `
                -User SYSTEM -RunLevel Highest -Force | Out-Null
            }
            Stop-Transcript
            if ($Prepare) {
              Start-Process cmd.exe -ArgumentList '/c echo.|"C:\OSMatesMove\Prepare for OSMates.cmd"' -Wait
            } else {
              & shutdown.exe /s /t 0
            }
            """#

        // At a start outside OSMates: what Windows sees, written once, BitLocker suspended for one start, and a shutdown.
        static let probeScript = #"""
            if ((Get-CimInstance Win32_ComputerSystem).Manufacturer -eq 'OSMates') { exit 0 }
            Start-Sleep -Seconds 60
            New-Item -ItemType Directory -Force -Path C:\ProgramData\OSMatesImportProbe | Out-Null
            $f = "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL"
            $r = @(Get-CimInstance SoftwareLicensingProduct -Filter $f)
            $b = Get-BitLockerVolume -MountPoint C: -ErrorAction SilentlyContinue
            $t = Get-Tpm -ErrorAction SilentlyContinue
            [pscustomobject]@{uuid=[string](Get-CimInstance Win32_ComputerSystemProduct).UUID;
              licenseStatus=$r[0].LicenseStatus;partialProductKey=$r[0].PartialProductKey;
              clientMachineID=(Get-CimInstance SoftwareLicensingService).ClientMachineID;
              bitLocker=[int]$b.ProtectionStatus;
              tpmProtector=(@($b.KeyProtector | ? KeyProtectorType -eq 'Tpm').Count -gt 0);
              tpmReady=[bool]$t.TpmReady} | ConvertTo-Json -Compress |
              Set-Content -Path ("C:\ProgramData\OSMatesImportProbe\" + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmss') + '.json')
            if ($b.ProtectionStatus -eq 1) { & manage-bde.exe -protectors -disable C: -RebootCount 1 }
            & shutdown.exe /s /t 0
            """#

        // MARK: - The tests

        // A prepared VMDK folder in 2 GB pieces with a delta and a VMX file: the agent answers at the sign-in screen,
        // the pass installs the drivers and the network, and Windows keeps its UUID, license row and BitLocker.
        @Test(.timeLimit(.minutes(120)))
        func importsAPreparedVMDKMachine() async throws {
            let environment = try #require(environment)
            var run = try ImportCase("vmdk", environment)
            defer { run.cleanUp() }
            let clone = try await run.cloneTheBase()
            let before = try run.reading(of: clone)
            try await run.movesOut(clone, prepares: true)

            let folder = run.folder.appending(path: "Windows 11", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let disk = try run.disk(of: clone)
            try run.qemuImg(
                ["convert", "-O", "vmdk", "-o", "subformat=twoGbMaxExtentSparse", disk.path, "Windows 11.vmdk"],
                in: folder)
            try run.qemuImg(
                ["create", "-f", "vmdk", "-b", "Windows 11.vmdk", "-F", "vmdk", "Windows 11-000001.vmdk"], in: folder)
            let uuid = try #require(UUID(uuidString: before.uuid))
            try ImportFixtures.vmx(
                name: "Windows 11", uuidBIOS: Self.uuidBIOS(uuid), cpus: 4, memoryMiB: 6144,
                disks: [ImportFixtures.VMXDisk("nvme0:0", "Windows 11-000001.vmdk")]
            ).write(to: folder.appending(path: "Windows 11.vmx"))
            try run.deletes(clone)

            let imported = try run.imports(folder, ["--password-stdin"])
            #expect(try environment.info(of: imported).configuration?.id.rawValue == uuid)
            try await run.firstStartShowsTheFramebufferUntilThePass(imported)
            try run.passInstalledTheDrivers(of: imported)
            try run.hasAnAddress(imported)
            let after = try run.reading(of: imported)
            #expect(after.identity == before.identity, "before \(before), after \(after)")
            try await run.bitLockerComesBack(on: imported)
            try await run.restartsWithoutRecovery(imported)
            try await run.showsOneMonitorAfterSignIn(imported)
            let info = try environment.run(environment.cli, "vm", "info", imported)
            #expect(info.contains("Imported from Windows 11"), "\(info)")
            #expect(info.contains("Windows sees the same PC"), "\(info)")
            #expect(info.contains("Stays behind:\n- The TPM"), "\(info)")
            try await environment.stopsAndWaits(imported)
            try await run.startsAlone(imported, "--wait", "agent")
            #expect(
                try run.discs(in: imported) == WindowsDiscs(drives: 1, osmates: 0),
                "a cold start after a run with the agent has the person's empty drive and no OSMATES disc")
        }

        // An unprepared .hdd folder of an expanding image under an empty top, with the UUID pasted: the disc comes at
        // each cold start until a run with the agent, which a person installs from it, and a suspension and a memory
        // snapshot keep the disc they were saved with.
        @Test(.timeLimit(.minutes(150)))
        func importsAnUnpreparedExpandingDisk() async throws {
            let environment = try #require(environment)
            var run = try ImportCase("hdd", environment)
            defer { run.cleanUp() }
            let clone = try await run.cloneTheBase()
            let before = try run.reading(of: clone)
            // No recovery key in the test: BitLocker stays suspended until the test resumes it.
            _ = try environment.guestOutput(
                clone, "manage-bde.exe", "-protectors", "-disable", "C:", "-RebootCount", "0")
            try await run.movesOut(clone, prepares: false)

            let folder = run.folder.appending(path: "Windows 11.hdd", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let disk = try run.disk(of: clone)
            let size = try #require(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            try ImportFixtures.writeExpandingImage(fromRAW: disk, to: folder.appending(path: "Windows 11.hds"))
            let empty = run.folder.appending(path: "empty.raw")
            FileManager.default.createFile(atPath: empty.path, contents: nil)
            try FileHandle(forWritingTo: empty).truncate(atOffset: UInt64(size))
            try ImportFixtures.writeExpandingImage(fromRAW: empty, to: folder.appending(path: "Windows 11-top.hds"))
            try FileManager.default.removeItem(at: empty)
            let root = "{\(UUID().uuidString.lowercased())}"
            let top = "{\(UUID().uuidString.lowercased())}"
            try ImportFixtures.diskDescriptor(
                sectors: size / 512, blockSize: 2048,
                images: [
                    ImportFixtures.XMLImage(guid: root, file: "Windows 11.hds"),
                    ImportFixtures.XMLImage(guid: top, file: "Windows 11-top.hds", parent: root),
                ], top: top
            ).write(to: folder.appending(path: "DiskDescriptor.xml"))
            try run.deletes(clone)

            let imported = try run.imports(folder, ["--system-uuid", before.uuid, "--password-stdin"])
            let failure = environment.failure(["vm", "start", imported, "--no-window", "--wait", "agent"])
            #expect(failure?.contains("Install OSMates") == true, "\(failure ?? "it answered")")
            #expect(try environment.info(of: imported).agentNeverAnswered)
            #expect(try environment.stored(imported).agentAnsweredInLastRun != true)

            try environment.run(environment.cli, "vm", "sign-in", imported)
            try environment.run(environment.cli, "snapshot", "create", imported, "--name", "before-agent", "--memory")
            try run.installsTheAgentFromTheDisc(imported)
            #expect(
                try await environment.eventually(timeout: .seconds(300), every: .seconds(5)) {
                    (try? environment.guestOutput(imported, "cmd.exe", "/c", "ver"))?.contains("Windows") == true
                }, "the agent Install OSMates installed did not answer in 5 minutes")
            #expect(
                try await environment.eventually(timeout: .seconds(600), every: .seconds(10)) {
                    try environment.info(of: imported).configuration?.windowsDrivers != nil
                }, "the pass did not record the drivers")
            try run.passInstalledTheDrivers(of: imported)

            try environment.run(environment.cli, "vm", "suspend", imported)
            try await run.startsAlone(imported, "--wait", "agent")
            #expect(
                try run.discs(in: imported) == WindowsDiscs(drives: 2, osmates: 1),
                "a resume keeps the OSMATES drive its state was saved with")

            try await environment.stopsAndWaits(imported)
            try await run.startsAlone(imported, "--wait", "agent")
            #expect(
                try run.discs(in: imported) == WindowsDiscs(drives: 1, osmates: 0),
                "a cold start after a run with the agent has only the person's drive")
            _ = try environment.guestOutput(imported, "manage-bde.exe", "-protectors", "-enable", "C:")
            try await run.restartsWithoutRecovery(imported)
            let after = try run.reading(of: imported)
            #expect(after.identity == before.identity, "before \(before), after \(after)")
            #expect(after.bitLocker == 1 && after.tpmProtector, "\(after)")

            try environment.run(environment.cli, "snapshot", "revert", imported, "before-agent")
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.virtualMachines().first { $0.name == imported }?.state == .running
                }, "the memory snapshot from before the agent did not resume with its disc")
            try await environment.stopsAndWaits(imported)
            #expect(try environment.stored(imported).agentAnsweredInLastRun == false)
            try await run.startsAlone(imported)
            let running = try environment.virtualMachines().first { $0.name == imported }
            #expect(running?.state == .running, "a cold start after a run without the agent brings the disc back")
        }

        // A config.plist bundle of a compressed qcow2 that QEMU ran first with -uuid and no TPM: Windows sees the same
        // UUID here as there, and the same license row.
        @Test(
            .timeLimit(.minutes(120)),
            .enabled(if: WindowsImportSettings.runsQEMU, "Set OSMATES_IMPORT_QEMU=1 with Homebrew's QEMU."))
        func importsAQEMURanMachine() async throws {
            let environment = try #require(environment)
            if let missing = QEMURun.missing {
                Issue.record("OSMATES_IMPORT_QEMU needs \(missing)")
                return
            }
            var run = try ImportCase("qemu", environment)
            defer { run.cleanUp() }
            let clone = try await run.cloneTheBase()
            let before = try run.reading(of: clone)
            try await run.movesOut(clone, prepares: true, probes: true)

            let folder = run.folder.appending(path: "Windows", directoryHint: .isDirectory)
            let data = folder.appending(path: "Data", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            let disk = try run.disk(of: clone)
            try run.qemuImg(["convert", "-O", "qcow2", "-c", disk.path, "disk.qcow2"], in: data)
            let uuid = try #require(UUID(uuidString: before.uuid))
            try ImportFixtures.machinePlist(
                name: "Windows", uuid: uuid.uuidString, cpus: 4, memoryMiB: 6144,
                drives: [ImportFixtures.PlistDrive("disk.qcow2", interface: "NVMe")]
            ).write(to: folder.appending(path: "config.plist"))
            try run.deletes(clone)

            let ran = try QEMURun(
                disk: data.appending(path: "disk.qcow2"), uuid: uuid,
                folder: run.folder.appending(path: "qemu", directoryHint: .isDirectory)
            ).run()
            print("Windows import QEMU run: exit \(ran.status) after \(ran.took)")
            #expect(ran.status == 0 && ran.took < QEMURun.bound, "\(ran.log.suffix(2000))")

            let imported = try run.imports(folder, ["--password-stdin"])
            try await run.startsAlone(imported, "--wait", "agent")
            let probe = try environment.guestOutput(
                imported, "powershell.exe", "-NoProfile", "-Command",
                "Get-Content (Get-ChildItem \(Self.probeFolder) -Filter *.json | Select-Object -First 1).FullName")
            let underQEMU = try JSONDecoder().decode(Reading.self, from: Data(probe.utf8))
            let after = try run.reading(of: imported)
            print("Windows import under QEMU: \(underQEMU); after: \(after)")
            #expect(underQEMU.uuid.uppercased() == uuid.uuidString)
            #expect(after.uuid.uppercased() == uuid.uuidString)
            #expect(try environment.info(of: imported).configuration?.id.rawValue == uuid)
            #expect(after.identity == underQEMU.identity, "under QEMU \(underQEMU), after \(after)")
            // The start the preparation suspended BitLocker for was QEMU's, without a TPM: C: keeps its TPM protector,
            // and protection turned back on here seals it to this machine's TPM.
            #expect(underQEMU.tpmReady != true && after.tpmProtector, "under QEMU \(underQEMU), after \(after)")
            if after.bitLocker != 1 {
                _ = try environment.guestOutput(imported, "manage-bde.exe", "-protectors", "-enable", "C:")
            }
            try await run.bitLockerComesBack(on: imported)
        }

        // uuid.bios: SMBIOS's bytes, two groups of eight, as Microsoft's example writes them.
        static func uuidBIOS(_ uuid: UUID) -> String {
            let hex = uuid.mixedEndianBytes.map { String(format: "%02x", $0) }
            return hex[0..<8].joined(separator: " ") + "-" + hex[8..<16].joined(separator: " ")
        }
    }
}

struct WindowsDiscs: Equatable {
    var drives: Int
    var osmates: Int
}

// One test's machines and files: every name is recorded when it is made, and only those are deleted.
struct ImportCase {
    typealias Suite = IntegrationTests.WindowsImport

    let environment: IntegrationEnvironment
    let label: String
    let folder: URL
    private(set) var made: [String] = []

    init(_ label: String, _ environment: IntegrationEnvironment) throws {
        self.environment = environment
        self.label = label
        folder = environment.workDirectory.appending(
            path: "import-\(label)-\(UUID().uuidString.prefix(6).lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func cleanUp() {
        for name in made {
            environment.remove(name)
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private mutating func name(_ role: String) -> String {
        let name = "import-\(label)-\(role)-\(UUID().uuidString.prefix(6).lowercased())"
        made.append(name)
        return name
    }

    mutating func cloneTheBase() async throws -> String {
        let base = try #require(Suite.base)
        let clone = name("clone")
        try environment.run(environment.cli, "vm", "clone", base, clone)
        let cloned = try environment.lastEvent(of: clone)
        let record = (try? environment.stored(clone))?.windowsDrivers
        print(
            "\(clone) before its first start: driver set \(record?.set ?? "none"), current \(WindowsDriverSet.current.id)"
        )
        try await startsAlone(clone, "--wait", "agent")
        let windows = IntegrationTests.Windows()
        try await windows.settlesAfterItsFirstStart(clone, after: cloned, recorded: record?.set, in: environment)
        // The base's C: is encrypted without a protector; the other app's Windows has BitLocker on with its TPM
        // (ADR-0117).
        let encryption = try await windows.turnsBitLockerOn(clone, in: environment)
        try #require(encryption?.protectors.contains("Tpm") == true, "\(String(describing: encryption))")
        print(
            "Windows import \(clone): BitLocker on, "
                + "\(WindowsLibrary.unsharedBytes(of: try disk(of: clone)).map(String.init) ?? "-") bytes of its own")
        return clone
    }

    func deletes(_ name: String) throws {
        try environment.run(environment.cli, "vm", "delete", name)
    }

    // One guest at a time: nothing else runs when a machine of the test starts.
    func startsAlone(_ name: String, _ options: String...) async throws {
        let running = try environment.virtualMachines().filter { $0.state != .stopped && $0.name != name }
        try #require(running.isEmpty, "\(running.map(\.name)) run, and the suite runs one guest at a time")
        let started = try IntegrationEnvironment.finished(
            environment.cli, ["vm", "start", name, "--no-window"] + options, timeout: .seconds(1200))
        #expect(started.worked, "\(started.errors)")
    }

    func reading(of name: String) throws -> Suite.Reading {
        let output = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Suite.readingScript)
        let licensing = try? environment.guestOutput(
            name, "cscript.exe", "//nologo", #"C:\Windows\System32\slmgr.vbs"#, "/dli")
        print("Windows import \(name): \(output)\n\(licensing ?? "slmgr /dli did not answer")")
        return try JSONDecoder().decode(Suite.Reading.self, from: Data(output.utf8))
    }

    func disk(of name: String) throws -> URL {
        let machine = try #require(try environment.virtualMachines().first { $0.name == name }, "\(name) is listed")
        return MachineBundle(library: FileMachineStore.defaultLibrary, id: machine.id).rootDisk
    }

    func qemuImg(_ arguments: [String], in directory: URL) throws {
        try IntegrationEnvironment.run(Suite.qemuImg, arguments, in: directory, timeout: .seconds(3600))
    }

    // The disc's files as `vm import --preparation-disc` writes them, the move-out script, and a task that runs it as
    // SYSTEM 10 seconds after the reply; the machine then shuts itself down.
    func movesOut(_ name: String, prepares: Bool, probes: Bool = false) async throws {
        let disc = folder.appending(path: "preparation.iso")
        try environment.run(environment.cli, "vm", "import", "--preparation-disc", disc.path)
        let mounted = folder.appending(path: "disc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mounted, withIntermediateDirectories: true)
        let hdiutil = URL(filePath: "/usr/bin/hdiutil")
        try environment.run(hdiutil, "attach", "-readonly", "-nobrowse", "-mountpoint", mounted.path, disc.path)
        let files = folder.appending(path: "move", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        do {
            for file in [
                AgentDisc.agentFileName, AgentDisc.prepareFileName, AgentDisc.installFileName,
            ] {
                try FileManager.default.copyItem(at: mounted.appending(path: file), to: files.appending(path: file))
            }
        } catch {
            _ = try? environment.run(hdiutil, "detach", mounted.path)
            throw error
        }
        try environment.run(hdiutil, "detach", mounted.path)
        try Data(Suite.moveOutScript.utf8).write(to: files.appending(path: "move-out.ps1"))
        try Data(Suite.probeScript.utf8).write(to: files.appending(path: "probe.ps1"))
        _ = try environment.guestOutput(name, "cmd.exe", "/c", "mkdir", Suite.moveFolder)
        for file in try FileManager.default.contentsOfDirectory(atPath: files.path) {
            try environment.run(
                environment.cli, "vm", "copy", files.appending(path: file).path, "\(name):\(Suite.moveFolder)\\")
        }
        let switches = (prepares ? " -Prepare" : "") + (probes ? " -Probe" : "")
        _ = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass "
                + "-File \(Suite.moveFolder)\\move-out.ps1\(switches)'; "
                + "$t = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(10); "
                + "Register-ScheduledTask -TaskName OSMatesMoveOut -Action $a -Trigger $t -User SYSTEM -RunLevel Highest "
                + "-Force | Out-Null")
        try #require(
            try await environment.eventually(timeout: .seconds(900), every: .seconds(5)) {
                try environment.virtualMachines().first { $0.name == name }?.state == .stopped
            }, "\(name) did not shut down after the move-out")
    }

    // The source as `vm import` takes it, with the suite's password; the new machine's name.
    mutating func imports(_ source: URL, _ options: [String]) throws -> String {
        let imported = name("import")
        // `finished` holds the survey to cli/vm/import.check.json (ADR-0130).
        let survey = try IntegrationEnvironment.run(
            environment.cli, ["vm", "import", source.path, "--check", "--json"])
        #expect(survey.contains("\"leftBehind\""), "\(survey)")
        let started = ContinuousClock.now
        let output = try IntegrationEnvironment.run(
            environment.cli, ["vm", "import", source.path, "--name", imported] + options,
            input: options.contains("--password-stdin") ? IntegrationTests.Windows.password + "\n" : nil,
            timeout: .seconds(3600))
        print("Windows import of \(source.lastPathComponent) in \(ContinuousClock.now - started): \(output)")
        #expect(output.contains("Its disk was converted from") && output.contains("Stays behind:"), "\(output)")
        return imported
    }

    // The firmware framebuffer shows while the pass runs, and the virtio GPU once its display driver is in (ADR-0114).
    func firstStartShowsTheFramebufferUntilThePass(_ name: String) async throws {
        let mark = try environment.lastEvent(of: name)
        async let answered: Void = firstStartAnswersBeforeSignIn(name)
        var sources: [DisplaySource] = []
        let passed = try await environment.eventually(timeout: .seconds(900), every: .seconds(2)) {
            if let source = try? environment.info(of: name).display?.source, sources.last != source {
                sources.append(source)
            }
            return try environment.event("Windows drivers \(WindowsDriverSet.current.name): ", of: name, after: mark)
                != nil
        }
        try await answered
        print("Windows import \(name): the display's sources from the start to the pass's end: \(sources)")
        #expect(passed, "no pass ended")
        // Before the firmware gives the ramfb a mode, the display shows the GPU's scanout, which nothing drew on.
        #expect(sources.contains(.firmware), "the firmware framebuffer before the pass ended: \(sources)")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                try environment.info(of: name).display?.source == .gpu
            }, "the GPU after the pass")
    }

    func firstStartAnswersBeforeSignIn(_ name: String) async throws {
        let started = ContinuousClock.now
        try await startsAlone(name, "--wait", "agent")
        let took = ContinuousClock.now - started
        print("Windows import \(name): the agent answered \(took) after the start")
        #expect(took < .seconds(600))
        let failure = environment.failure(["vm", "exec", name, "--desktop", "--", "whoami.exe"])
        #expect(failure?.contains("Nobody is signed in") == true, "\(failure ?? "it ran on a desktop")")
    }

    // From the pass's snapshot of the machine as imported, viogpudo, netkvm and viofs installed, not kept.
    func passInstalledTheDrivers(of name: String) throws {
        let info = try environment.info(of: name)
        let record = try #require(info.configuration?.windowsDrivers, "\(name) has no driver record")
        let outcomes = Dictionary(uniqueKeysWithValues: record.results.map { ($0.item, $0.outcome) })
        for item in [WindowsDriverResult.Item.viogpudo, .netkvm, .viofs] {
            #expect(outcomes[item] == .installed || outcomes[item] == .installedAtRestart, "\(record.results.spoken)")
        }
        let snapshot = info.snapshots.first { $0.id == record.snapshot }
        #expect(snapshot?.name.hasPrefix("Before Windows drivers ") == true, "\(info.snapshots.map(\.name))")
    }

    func hasAnAddress(_ name: String) throws {
        let addresses = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-NetIPAddress -AddressFamily IPv4 | ? { $_.IPAddress -notlike '127.*' -and "
                + "$_.IPAddress -notlike '169.254.*' }).IPAddress")
        #expect(!addresses.isEmpty, "\(name) has no IPv4 address")
    }

    // Windows protects C: again on the new TPM once the suspension's start has passed.
    func bitLockerComesBack(on name: String) async throws {
        var last: Suite.Reading?
        let back = try await environment.eventually(timeout: .seconds(300), every: .seconds(15)) {
            last = try? reading(of: name)
            return last?.bitLocker == 1 && last?.tpmProtector == true
        }
        #expect(back, "BitLocker of C: is not on with a TPM protector: \(String(describing: last))")
    }

    // An agent that answers after the restart is a Windows past BitLocker's recovery screen.
    func restartsWithoutRecovery(_ name: String) async throws {
        let mark = try environment.lastEvent(of: name)
        _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
        #expect(
            try await environment.eventually(timeout: .seconds(600), every: .seconds(5)) {
                try environment.event("the guest restarted", of: name, after: mark) != nil
                    && (try? environment.guestOutput(name, "cmd.exe", "/c", "ver"))?.contains("Windows") == true
            }, "\(name) did not come back after a restart")
    }

    // The display/set after the pass's display driver: one monitor on the signed-in desktop.
    func showsOneMonitorAfterSignIn(_ name: String) async throws {
        try environment.run(environment.cli, "vm", "sign-in", name)
        var screens = ""
        let one = try await environment.eventually(timeout: .seconds(120), every: .seconds(5)) {
            screens =
                (try? environment.guestOutput(
                    name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                    "Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.Screen]::AllScreens.Count"))
                ?? ""
            return screens == "1"
        }
        #expect(one, "\(name) shows \(screens) monitors after sign-in")
    }

    // The DVD drives Windows sees, the person's empty one among them (ADR-0152), and those with the OSMATES disc.
    func discs(in name: String) throws -> WindowsDiscs {
        let line = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "$d = @(Get-CimInstance Win32_CDROMDrive); "
                + "\"$($d.Count)|$(@($d | Where-Object VolumeName -eq '\(AgentDisc.volumeName)').Count)\"")
        let counts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").compactMap { Int($0) }
        guard counts.count == 2 else { return WindowsDiscs(drives: -1, osmates: -1) }
        return WindowsDiscs(drives: counts[0], osmates: counts[1])
    }

    // Run, then the command Install OSMates.cmd from whichever drive holds it, and Yes at UAC.
    func installsTheAgentFromTheDisc(_ name: String) throws {
        try environment.run(environment.cli, "vm", "key", name, "cmd+r")
        try environment.run(environment.cli, "vm", "wait", name, "--until", "stable", "--timeout", "10")
        screen(of: name, before: "1-type")
        try environment.run(
            environment.cli, "vm", "type", name,
            #"cmd /c for %d in (D E F G H I) do @if exist "%d:\Install OSMates.cmd" "%d:\Install OSMates.cmd""# + "\n")
        try environment.run(environment.cli, "vm", "wait", name, "--until", "stable", "--timeout", "20")
        screen(of: name, before: "2-alt-y")
        try environment.run(environment.cli, "vm", "key", name, "alt+y")
        screen(of: name, before: "3-after", settling: true)
    }

    // The screen before each key of the blind install, kept when OSMATES_IMPORT_SCREENS names a folder: the agent is
    // not up yet, so a screenshot is all there is to read.
    func screen(of name: String, before step: String, settling: Bool = false) {
        guard let folder = ProcessInfo.processInfo.environment["OSMATES_IMPORT_SCREENS"] else { return }
        if settling {
            _ = try? environment.run(environment.cli, "vm", "wait", name, "--until", "stable", "--timeout", "20")
        }
        _ = try? environment.run(environment.cli, "vm", "screenshot", name, "--output", "\(folder)/\(name)-\(step).png")
    }
}
