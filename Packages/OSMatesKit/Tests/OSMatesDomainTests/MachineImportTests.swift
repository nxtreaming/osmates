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

    // The other app's name, as the person called the machine there (ADR-0235 point 6).
    @Test func namesTheMachineAsTheOtherAppDid() {
        #expect(ImportSurvey.name(from: "Windows 11", system: .windows) == "Windows 11")
        #expect(ImportSurvey.name(from: "  ARM64   Work PC ", system: .windows) == "ARM64 Work PC")
        #expect(ImportSurvey.name(from: "Ωμέγα", system: .linux) == "Ωμέγα")
        #expect(ImportSurvey.name(from: "a/b", system: .windows) == "Windows")
    }

    @Test func takesWindowsUserNamesOnly() {
        for name in ["John Smith", "jdoe", "jane.doe", "a"] {
            #expect(WindowsAccountName.isValid(name), "\(name)")
        }
        for name in ["a/b", String(repeating: "x", count: 21), "..", " . ", "tab\there", "", "x@y", "a\\b"] {
            #expect(!WindowsAccountName.isValid(name), "\(name)")
        }
    }

    @Test func refusalsNameNoOSMatesCommandAndAtMostTwoActions() {
        let problems: [ImportProblem] = [
            .stillOpen(file: "Windows 11.vmx.lck"), .suspended, .encrypted, .outsideFolder(file: "base.vmdk"),
            .missingFile("disk-s001.vmdk"), .branchingSnapshots, .severalMachines, .severalSystemDisks,
            .nothingStarts(file: nil), .nothingStarts(file: "d.img"), .x86System(.windows), .x86System(.linux),
            .linuxBootEntryOnly, .macOSFilesMissing, .hardwareModelUnsupported, .unsupported(.seSparse),
            .unsupported(.layeredImage), .unsupported(.kernelBoot), .unsupported(.asifAlone), .malformed(.grainTable),
            .malformed(.macPlatform), .malformed(.auxiliaryStorage), .tooLarge(4 << 40),
            .changedWhileRead(file: "d.vmdk"), .librarySource, .identityInUse(machine: "win11"), .systemUUIDUnknown,
            .tooManyFiles(2000), .otherMachine,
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
        #expect(!ImportProblem.suspended.explanation.description.contains("Windows"))
        #expect(ImportProblem.hardwareModelUnsupported.explanation.kind == .failed)
    }

    // ADR-0147 point 9: an unsupported detail says what to do about it, and only some point at qemu-img.
    @Test func unsupportedSuggestionsFollowTheDetail() {
        let suggestion = { (detail: ImportDetail) in ImportProblem.unsupported(detail).explanation.suggestion ?? "" }
        #expect(suggestion(.layeredImage).hasPrefix("Delete its snapshots in its app"))
        #expect(suggestion(.kernelBoot).contains("UEFI"))
        #expect(suggestion(.asifAlone).contains("Linux from a Disk Image"))
        #expect(suggestion(.vhdx).contains("qemu-img convert"))
        #expect(ImportProblem.x86System(.linux).explanation.description.contains("BOOTX64.EFI"))
        #expect(ImportProblem.linuxBootEntryOnly.explanation.description.contains("--force-extra-removable"))
    }

    // POSIX's portable user name, for an imported Linux or macOS account (ADR-0147 point 3).
    @Test func takesPortableUserNamesForLinuxAndMacOS() {
        for name in ["me", "Jane.Doe", "build_01", "a-b", String(repeating: "x", count: 32)] {
            #expect(PosixAccountName.isValid(name), "\(name)")
        }
        for name in ["", "-me", "m e", "mé", "a/b", String(repeating: "x", count: 33), "a:b"] {
            #expect(!PosixAccountName.isValid(name), "\(name)")
        }
        #expect(GuestOperatingSystem.windows.acceptsImportedAccount("John Smith"))
        #expect(!GuestOperatingSystem.linux.acceptsImportedAccount("John Smith"))
        #expect(!GuestOperatingSystem.macOS.acceptsImportedAccount("John Smith"))
    }

    @Test func fallbackNamesFollowTheSystem() {
        #expect(ImportSurvey.name(from: "", system: .linux) == "Linux")
        #expect(ImportSurvey.name(from: "", system: .macOS) == "macOS")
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
        bad.suggestedName = "Not/A Name"
        #expect(throws: ImportProblem.malformed(.survey)) { try bad.checked() }
        var estimate = survey
        estimate.disk.estimate = (estimate.disk.virtualSize ?? 0) + 1
        #expect(throws: ImportProblem.malformed(.survey)) { try estimate.checked() }
    }

    // ADR-0147 points 1, 4, 5 and 7: a boot only with its system, a size missing only for ASIF, a digest only for
    // macOS, a MAC address only for Linux, and at most 15 other disks.
    @Test func aSurveyOfEachSystemKeepsItsOwnFields() throws {
        #expect(try ImportSurvey.linuxSample().checked() == .linuxSample())
        #expect(try ImportSurvey.linuxSample(asif: true).checked() == .linuxSample(asif: true))
        #expect(try ImportSurvey.macOSSample().checked() == .macOSSample())
        var otherSystem = ImportSurvey.linuxSample()
        otherSystem.system = .windows
        #expect(throws: ImportProblem.malformed(.survey)) { try otherSystem.checked() }
        var unsized = ImportSurvey.linuxSample()
        unsized.disk.virtualSize = nil
        #expect(throws: ImportProblem.malformed(.survey)) { try unsized.checked() }
        var unbooted = ImportSurvey.linuxSample()
        unbooted.boot = nil
        #expect(throws: ImportProblem.malformed(.survey)) { try unbooted.checked() }
        var digestless = ImportSurvey.macOSSample()
        digestless.platformDigest = nil
        #expect(throws: ImportProblem.malformed(.survey)) { try digestless.checked() }
        var upper = ImportSurvey.macOSSample()
        upper.platformDigest = String(repeating: "AB", count: 32)
        #expect(throws: ImportProblem.malformed(.survey)) { try upper.checked() }
        var windowsMAC = ImportSurvey.sample()
        windowsMAC.macAddress = MACAddress("00:0c:29:3e:4f:51")
        #expect(throws: ImportProblem.malformed(.survey)) { try windowsMAC.checked() }
        #expect(throws: ImportProblem.malformed(.survey)) { try ImportSurvey.linuxSample(otherDisks: 16).checked() }
        #expect(try ImportSurvey.linuxSample(otherDisks: 15).checked().otherDisks.count == 15)
    }

    @Test func linuxAndMacOSSayWhatCameAndTheirIdentity() {
        let linux = ImportSurvey.linuxSample()
        #expect(
            linux.sourceLine
                == "Linux for Arm, VMDK in 2 GB pieces; 32 GiB disk, 6 GiB used; 1 other disk, 64 MiB")
        #expect(linux.identityLine == "MAC address 00:0c:29:3e:4f:51, from its settings.")
        #expect(ImportSurvey.linuxSample(macAddress: nil).identityLine.contains("gets a new one"))
        #expect(!linux.leftBehindLines.contains { $0.contains("Windows Hello") })
        #expect(linux.leftBehindLines.contains("The firmware's boot entries and settings."))
        #expect(linux.leftBehindLines.contains("The other app's tools in Linux, until you uninstall them there."))
        #expect(ImportSurvey.linuxSample(controller: .sata).preparationNotes == [.initramfs(.sata)])
        #expect(ImportSurvey.linuxSample().preparationNotes.isEmpty)
        #expect(linux.preparationSteps[1].contains(AgentDisc.linuxInstallCommand))
        let asif = ImportSurvey.linuxSample(asif: true)
        #expect(asif.sourceLine.contains("ASIF; a 6 GiB file: its disk's size shows once converted"))
        #expect(asif.room == (12 << 30) + (64 << 20))
        let mac = ImportSurvey.macOSSample()
        #expect(mac.identityLine == ImportSurvey.macIdentityText(kept: true))
        #expect(mac.preparationSteps.isEmpty && mac.preparationNotes.isEmpty)
        #expect(!mac.leftBehindLines.contains { $0.contains("firmware") })
        #expect(ImportRecord(mac, identity: .kept).line.hasSuffix("it keeps its machine identifier."))
        #expect(ImportRecord(mac, identity: .kept).identityWarning == ImportSurvey.macIdentityText(kept: true))
        #expect(ImportRecord(linux, identity: .new).line.hasSuffix("it has a new MAC address."))
        #expect(ImportRecord(linux, identity: .new).identityWarning == nil)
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

// The OSMATES disc's scripts, which another app's Windows or Linux runs (ADR-0117, ADR-0147).
@Suite struct AgentDiscTests {
    @Test func holdsBothAgentsAndTheScripts() throws {
        let names = AgentDisc.scripts.map(\.name)
        #expect(names == [AgentDisc.prepareFileName, AgentDisc.installFileName, AgentDisc.linuxInstallFileName])
        let linux = try #require(AgentDisc.scripts.last.map { String(decoding: $0.contents, as: UTF8.self) })
        #expect(linux == CloudInitSeed.installScript(user: nil))
        #expect(AgentDisc.agentFileName != AgentDisc.linuxAgentFileName)
        #expect(AgentDisc.linuxInstallCommand.hasPrefix("d=$(findfs LABEL=OSMATES)"))
        #expect(AgentDisc.neverAnsweredHint(for: .linux).hasSuffix(AgentDisc.linuxInstallCommand))
        #expect(AgentDisc.neverAnsweredHint(for: .macOS).contains("OSMates Agent.pkg"))
    }

    @Test func bothScriptsAreASCIIWithCRLFAndNoEmDash() {
        for script in [AgentDisc.prepareScript, AgentDisc.installScript] {
            let ascii = script.unicodeScalars.allSatisfy(\.isASCII)
            #expect(ascii)
            #expect(!script.unicodeScalars.contains("\u{2014}"))
            let lines = script.components(separatedBy: "\r\n")
            #expect(lines.last == "" && !lines.dropLast().contains { $0.contains("\n") })
        }
    }

    @Test func eachElevatesItselfAndInstallsTheAgentOnlyWithoutItsService() {
        for script in [AgentDisc.prepareScript, AgentDisc.installScript] {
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
        let script = AgentDisc.prepareScript
        let steps = [
            "sc.exe config stornvme start= boot", "ProtectionStatus -eq 1",
            "manage-bde.exe -protectors -disable %SystemDrive% -RebootCount 1", "Win32_ComputerSystemProduct",
            "Set-Clipboard", "pause", "shutdown.exe /s /t 0",
        ]
        let positions = try steps.map { try #require(script.range(of: $0)?.lowerBound, "\($0)") }
        #expect(positions == positions.sorted())
        let install = AgentDisc.installScript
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

    // On the engine a required second drive after the person's, port 5, which no command changes (ADR-0152).
    @Test func setGuestToolsKeepsExactlyOneRequiredDriveAfterThePersons() {
        let tools = DiscDrive(disc: Self.bundle.agentDisc, isRequired: true)
        var spec = imported(answered: nil).spec(in: Self.bundle)
        #expect(spec.guestTools == true && spec.discDrives == [DiscDrive(), tools])
        spec.setGuestTools(true)
        #expect(spec.discDrives == [DiscDrive(), tools])
        spec.setGuestTools(false)
        #expect(spec.guestTools == false && spec.discDrives == [DiscDrive()])
        spec.setGuestTools(true)
        #expect(spec.discDrives == [DiscDrive(), tools] && spec.disks.count == 1)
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
            display: DisplaySpec(width: 1920, height: 1080), account: GuestAccount(user: "me"))
        #expect(mac.spec(in: Self.bundle).guestTools == true && mac.spec(in: Self.bundle).guestToolsDisc == nil)
    }

    // ADR-0147 point 3: Virtualization.framework has no optical drive, so the disc is a read-only disk there.
    @Test func theAgentDiscOnVirtualizationIsAReadOnlyDisk() throws {
        let linux = MachineConfiguration(
            name: "deb", operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 32 << 30, network: nil,
            account: GuestAccount(user: ""), imported: ImportRecord(.linuxSample(), identity: .kept))
        let spec = linux.spec(in: Self.bundle)
        #expect(spec.guestTools == true)
        #expect(spec.disks.last == DiskSpec(image: Self.bundle.agentDisc, readOnly: true))
        #expect(!spec.disks.contains { $0.image == Self.bundle.seed })
        try spec.validate()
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

    // MARK: - What an import adds (ADR-0147 points 3, 5 and 6)

    @Test func aSavedStateIsTakenByItsNameAtAnyDepth() {
        #expect(ImportSurvey.isSavedState("Windows 11-1.vmss"))
        #expect(ImportSurvey.isSavedState("States/One/Saved/State.VZVMSAVE"))
        #expect(!ImportSurvey.isSavedState("Windows 11-Snapshot1.vmsn"))
        #expect(!ImportSurvey.isSavedState("Data/vmstate"))
    }

    // Web pages stay blank in macOS 27 below 4 CPUs, and the survey doesn't know the macOS on the disk.
    @Test func aMacOSMachineBelowFourCPUsGetsFour() {
        var mac = ImportSurvey.macOSSample()
        mac.cpuCount = 2
        #expect(mac.raisesCPUCount && mac.importedCPUCount(default: 4, within: 2...10) == 4)
        #expect(
            mac.raisedCPUCountLine
                == "Its app gave it 2 CPUs and OSMates gives it 4: web pages stay blank in macOS 27 with fewer.")
        mac.cpuCount = 1
        #expect(mac.raisedCPUCountLine?.hasPrefix("Its app gave it 1 CPU and") == true)
        mac.cpuCount = 6
        #expect(!mac.raisesCPUCount && mac.importedCPUCount(default: 4, within: 2...10) == 6)
        #expect(mac.raisedCPUCountLine == nil)
        mac.cpuCount = nil
        #expect(!mac.raisesCPUCount && mac.importedCPUCount(default: 4, within: 2...10) == 4)
    }

    @Test func otherSystemsKeepTheirAppsCPUsWithinThisMac() {
        let linux = ImportSurvey.linuxSample()
        #expect(linux.cpuCount == 2 && !linux.raisesCPUCount && linux.raisedCPUCountLine == nil)
        #expect(linux.importedCPUCount(default: 4, within: 1...10) == 2)
        var windows = ImportSurvey.sample(cpuCount: 64, memorySize: 8 << 30)
        #expect(windows.importedCPUCount(default: 4, within: 2...10) == 10)
        windows.cpuCount = nil
        #expect(windows.importedCPUCount(default: 4, within: 2...10) == 4)
    }

    @Test func theRecordSaysTheRaiseOnlyWhenItHadOne() {
        var record = ImportRecord(.macOSSample(), identity: .kept)
        #expect(record.raisedCPUCountLine == nil)
        record.cpuCountInApp = 2
        #expect(record.raisedCPUCountLine == ImportSurvey.raisedCPUCountText(from: 2))
    }

    // OSMates points at each distribution's commands and never edits the guest's network settings.
    @Test func anImportedLinuxWithoutAnAddressIsPointedAtTheGuide() throws {
        let linux = ImportRecord(.linuxSample(), identity: .kept)
        let hint = try #require(linux.networkHint(for: .noAddress))
        #expect(hint.hasSuffix(ImportRecord.networkGuide))
        #expect(
            ImportRecord.networkGuide == "https://osmates.com/docs/known-issues#imported-linux-machine-has-no-network")
        #expect(linux.networkHint(for: .connected) == nil && linux.networkHint(for: nil) == nil)
        #expect(linux.networkHint(for: .noDNS(reason: "none answered")) == nil)
        #expect(ImportRecord(.macOSSample(), identity: .kept).networkHint(for: .noAddress) == nil)
        #expect(ImportRecord(.sample(), identity: .kept).networkHint(for: .noAddress) == nil)
    }
}
