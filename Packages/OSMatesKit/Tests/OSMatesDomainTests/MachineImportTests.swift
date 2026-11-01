import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// An imported machine's identity, name and account, and the words of each refusal (ADR-0117).
@Suite struct MachineImportTests {
    @Test func theSystemUUIDGoesBothWaysAndSMBIOSKeepsItsBytes() throws {
        let uuid = try #require(UUID(uuidString: "B6D43842-9000-753E-9406-B310EAFA2B1E"))
        let raw: [UInt8] = [
            0x42, 0x38, 0xD4, 0xB6, 0x00, 0x90, 0x3E, 0x75, 0x94, 0x06, 0xB3, 0x10, 0xEA, 0xFA, 0x2B, 0x1E,
        ]
        #expect(uuid.mixedEndianBytes == raw)
        #expect(UUID(mixedEndianBytes: raw) == uuid)
        #expect(UUID(mixedEndianBytes: Array(raw.prefix(15))) == nil)
        #expect(!UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)).isUsableSystemUUID)
        #expect(UUID(mixedEndianBytes: [UInt8](repeating: 0xFF, count: 16))?.isUsableSystemUUID == false)
        #expect(uuid.isUsableSystemUUID)
    }

    @Test func namesTheMachineByTheNameRule() {
        #expect(MachineImportName.from("Windows 11") == "windows-11")
        #expect(MachineImportName.from("Windows 11.bundle") == "windows-11-bundle")
        #expect(MachineImportName.from("  ARM64 · Work PC!! ") == "arm64-work-pc")
        #expect(MachineImportName.from("Ωμέγα") == MachineImportName.fallback)
        #expect(MachineImportName.from(String(repeating: "a", count: 80)).count == 59)
        #expect(MachineImportName.unique("windows-11", taken: ["windows-11", "windows-11-2"]) == "windows-11-3")
        #expect(MachineImportName.unique("windows", taken: []) == "windows")
    }

    @Test func takesWindowsUserNamesOnly() {
        for name in ["John Smith", "ngoqu", "dat.ngo", "a"] {
            #expect(WindowsAccountName.isValid(name), "\(name)")
        }
        for name in ["a/b", String(repeating: "x", count: 21), "..", " . ", "tab\there", "", "x@y", "a\\b"] {
            #expect(!WindowsAccountName.isValid(name), "\(name)")
        }
    }

    @Test func refusalsNameNoOSMatesCommandAndAtMostTwoActions() {
        let problems: [ImportProblem] = [
            .stillOpen(file: "Windows 11.vmx.lck"), .suspended, .encrypted, .outsideFolder(file: "base.vmdk"),
            .missingFile("disk-s001.vmdk"), .branchingSnapshots, .severalMachines, .severalWindowsDisks,
            .notWindows(nil, file: nil), .notWindows(.linux, file: "d.img"),
            .notWindows(.convertThenLinux, file: "d.vmdk"), .x64Windows, .unsupported(.seSparse),
            .malformed(.grainTable), .tooLarge(4 << 40), .changedWhileRead(file: "d.vmdk"), .librarySource,
            .identityInUse(machine: "win11"), .systemUUIDUnknown, .tooManyFiles(2000), .otherMachine,
        ]
        for problem in problems {
            let explanation = problem.explanation
            #expect(!explanation.description.contains("osmates "), "\(problem)")
            #expect(!explanation.description.contains("\u{2014}"), "\(problem)")
            #expect(explanation.actions.count <= Explanation.maximumActions)
        }
        #expect(ImportProblem.identityInUse(machine: "win11").explanation.kind == .failed)
        #expect(ImportProblem.changedWhileRead(file: "x").explanation.kind == .temporary)
        #expect(ImportProblem.suspended.explanation.kind == .wrongInput)
    }

    @Test func namesAreEscapedAndCut() {
        let name = "evil\u{1B}[2J" + String(repeating: "x", count: 400)
        let shown = ImportProblem.shown(name)
        #expect(!shown.contains("\u{1B}") && shown.utf8.count <= ImportSurvey.maximumName + 3)
    }

    @Test func aSurveyUnderItsBoundsIsTakenAndOtherwiseRefused() throws {
        let survey = ImportSurvey.sample()
        #expect(try survey.checked() == survey)
        var long = survey
        long.sourceName = String(repeating: "x", count: 300)
        #expect(throws: ImportProblem.malformed(.survey)) { try long.checked() }
        var bad = survey
        bad.suggestedName = "Not A Name"
        #expect(throws: ImportProblem.malformed(.survey)) { try bad.checked() }
        var estimate = survey
        estimate.disk.estimate = estimate.disk.virtualSize + 1
        #expect(throws: ImportProblem.malformed(.survey)) { try estimate.checked() }
    }

    @Test func saysWhatCameAndWhatStaysBehind() {
        let survey = ImportSurvey.sample()
        #expect(
            survey.sourceLine
                == "Windows 11 for Arm, VMDK in 2 GB pieces, 1 snapshot below the current state; 64 GiB disk, 13 GiB used"
        )
        #expect(survey.identityLine.contains("B6D43842-9000-753E-9406-B310EAFA2B1E"))
        #expect(survey.leftBehindLines.contains { $0.contains("Windows Hello") })
        #expect(survey.leftBehindLines.contains(ImportSurvey.bitLockerText))
        let record = ImportRecord(survey, identity: .kept)
        #expect(record.line == "Imported from Windows 11 (VMDK in 2 GB pieces); Windows sees the same PC.")
        #expect(record.convertedLine.hasPrefix("Its disk was converted from Windows 11"))
        #expect(record.leftBehindLines == survey.leftBehindLines)
        #expect(LeftBehind.listed(record.leftBehindLines).first == "Stays behind:")
        #expect(LeftBehind.listed([]).isEmpty)
        #expect(ImportRecord(survey, identity: .new).line.contains("a new PC"))
    }
}

// The OSMATES disc's scripts, which another app's Windows runs (ADR-0117).
@Suite struct WindowsAgentDiscTests {
    @Test func bothScriptsAreASCIIWithCRLFAndNoEmDash() {
        for script in [WindowsAgentDisc.prepareScript, WindowsAgentDisc.installScript] {
            let ascii = script.unicodeScalars.allSatisfy(\.isASCII)
            #expect(ascii)
            #expect(!script.unicodeScalars.contains("\u{2014}"))
            let lines = script.components(separatedBy: "\r\n")
            #expect(lines.last == "" && !lines.dropLast().contains { $0.contains("\n") })
        }
    }

    @Test func eachElevatesItselfAndInstallsTheAgentOnlyWithoutItsService() {
        for script in [WindowsAgentDisc.prepareScript, WindowsAgentDisc.installScript] {
            #expect(script.contains("fltmc >nul 2>&1") && !script.contains("net session"))
            #expect(script.contains("Start-Process -FilePath '%~f0' -Verb RunAs"))
            #expect(script.contains("sc.exe query OSMatesAgent"))
            #expect(script.contains("if %errorlevel% equ 1060 ("))
            #expect(script.contains("\"%~dp0osmates-agent.exe\" install"))
            for setting in WindowsAnswerFile.machineSettings {
                #expect(script.contains(setting), "\(setting)")
            }
            #expect(!script.contains("StartOverride"))
        }
    }

    @Test func prepareAddsTheMoveStepsInOrder() throws {
        let script = WindowsAgentDisc.prepareScript
        let steps = [
            "sc.exe config stornvme start= boot", "ProtectionStatus -eq 1",
            "manage-bde.exe -protectors -disable %SystemDrive% -RebootCount 1", "Win32_ComputerSystemProduct",
            "Set-Clipboard", "pause", "shutdown.exe /s /t 0",
        ]
        let positions = try steps.map { try #require(script.range(of: $0)?.lowerBound, "\($0)") }
        #expect(positions == positions.sorted())
        let install = WindowsAgentDisc.installScript
        for step in steps where step != "pause" {
            #expect(!install.contains(step), "\(step)")
        }
        #expect(install.contains("The drivers follow by themselves in a few minutes."))
    }

    @Test func theMachineSettingsAreTheFirstLogons() {
        #expect(Array(WindowsAnswerFile.machineSettings.prefix(4)) == WindowsAnswerFile.bootAndPowerSettings)
        #expect(WindowsAnswerFile.machineSettings.last == WindowsAnswerFile.secureBootServicing)
    }
}

// The first-run tools of an imported Windows machine: its OSMATES disc while its agent has yet to answer (ADR-0117).
@Suite struct GuestToolsDiscTests {
    static let bundle = MachineBundle(url: URL(filePath: "/tmp/m.osmate"))

    func imported(answered: Bool?) -> MachineConfiguration {
        MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 1920, height: 1080), account: GuestAccount(user: ""),
            agentAnsweredInLastRun: answered,
            imported: ImportRecord(.sample(), identity: .kept))
    }

    @Test func setGuestToolsKeepsExactlyOneDiscLast() {
        var spec = imported(answered: nil).spec(in: Self.bundle)
        #expect(spec.guestTools == true && spec.disks.last == .opticalDisc(Self.bundle.agentDisc))
        spec.setGuestTools(true)
        #expect(spec.disks.count { $0.media == .opticalDisc } == 1)
        spec.setGuestTools(false)
        #expect(spec.guestTools == false && !spec.disks.contains { $0.media == .opticalDisc })
        spec.setGuestTools(true)
        #expect(spec.disks.last == .opticalDisc(Self.bundle.agentDisc) && spec.disks.count == 2)
    }

    @Test func anImportedWindowsCarriesTheDiscUntilItsAgentAnswered() {
        for answered in [nil, false] {
            let spec = imported(answered: answered).spec(in: Self.bundle)
            #expect(spec.guestTools == true && spec.guestToolsDisc == Self.bundle.agentDisc)
        }
        let answered = imported(answered: true).spec(in: Self.bundle)
        #expect(answered.guestTools == false && answered.disks.count == 1)
    }

    @Test func anotherWindowsAndLinuxCarryNone() {
        var windows = imported(answered: nil)
        windows.imported = nil
        let spec = windows.spec(in: Self.bundle)
        #expect(spec.guestTools == nil && spec.guestToolsDisc == nil && spec.disks.count == 1)
        let mac = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            display: DisplaySpec(width: 1920, height: 1080), account: GuestAccount(user: "dat"))
        #expect(mac.spec(in: Self.bundle).guestTools == true && mac.spec(in: Self.bundle).guestToolsDisc == nil)
    }

    @Test func aVirtualizationBootTakesNoDisc() {
        var spec = VirtualMachineSpec(
            name: "x", cpuCount: 2, memorySize: 1 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/tmp/nvram"))),
            disks: [DiskSpec(image: URL(filePath: "/tmp/disk.img"))])
        spec.guestToolsDisc = URL(filePath: "/tmp/agent.iso")
        #expect(throws: VirtualMachineSpecError.guestToolsDiscNotHere) { try spec.validate() }
    }

    @Test func readyNoticesSayHowTheMachineCame() {
        let id = VirtualMachineID()
        let body = { (kind: CreationKind) in
            Notice(id: .ready(id), sequence: 1, subject: .ready(machine: id, name: "w", kind: kind)).body
        }
        #expect(body(.imported) == "Its disk finished converting.")
        #expect(body(.installed(.windows)) == "Windows finished installing.")
        #expect(body(.downloaded) == "Its disk image finished downloading.")
    }
}
