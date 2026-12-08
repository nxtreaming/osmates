import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesImages
import OSMatesPlatform
import Testing

// OSMates' own engine on Hypervisor.framework (ADR-0018) runs EDK2 from Debian's archive.
extension IntegrationTests {
    @Suite struct HypervisorEngine {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(10)))
        func bootsUEFIFirmwareToItsShell() async throws {
            let environment = try #require(environment)
            let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(.edk2)
            let (spec, work) = try await environment.makeFirmwareMachine(named: "uefi-shell")
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)

            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    environment.console(of: spec).contains("Shell>")
                }, "\(environment.console(of: spec).suffix(2000))")
            #expect(environment.console(of: spec).contains("UEFI firmware (version \(firmware.version)"))
            // The firmware ignores the power button, so the worker turns the machine off after its 30 seconds, and
            // says so (ADR-0049).
            try environment.run(environment.cli, "vm", "stop", spec.id.description)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            let detail = try environment.status(of: spec)?.detail
            #expect(detail?.contains("did not shut down within 30 seconds") == true, "\(detail ?? "no detail")")
        }

        // The shell's reset command resets the machine through PSCI; the firmware starts again, and the keyboard
        // still types. A frame from before the reset is refused after it, at the same size (ADR-0108).
        @Test(.timeLimit(.minutes(10)))
        func resetsAndBootsAgain() async throws {
            let environment = try #require(environment)
            let (spec, work) = try await environment.makeFirmwareMachine(
                named: "uefi-reset", display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    Self.text(of: environment.console(of: spec)).hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1000))")
            let file = environment.workDirectory.appending(path: "uefi-reset.png")
            let shot = try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", file.path)
            let before = try IntegrationTests.DisplayControl.frame(in: shot)
            let size = try #require(shot.firstMatch(of: /Saved ([0-9]+ x [0-9]+) screenshot/)?.output.1, "\(shot)")
            try environment.run(environment.cli, "vm", "type", spec.name, "reset\n")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let text = Self.text(of: environment.console(of: spec))
                    return text.components(separatedBy: "UEFI firmware (version").count == 3
                        && text.hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1500))")
            #expect(try environment.status(of: spec)?.state == .running)
            // ADR-0060: every restart is an event, counted only for Windows.
            let restarts = try environment.events(of: spec).filter { $0.contains("the guest restarted") }
            #expect(restarts.count == 1 && restarts.allSatisfy { $0.hasSuffix("the guest restarted") }, "\(restarts)")
            #expect(try !environment.events(of: spec).contains { $0.contains("Stop code") })
            let refusal = #expect(throws: CommandFailure.self) {
                try environment.run(environment.cli, "vm", "move", spec.name, "10", "10", "--frame", "\(before)")
            }
            #expect(refusal?.status == 65, "\(String(describing: refusal))")
            #expect(refusal?.output.contains("It shows \(size) now.") == true, "\(String(describing: refusal))")
            let started = ContinuousClock.now
            try environment.run(
                environment.cli, "vm", "wait", spec.name, "--since", "\(before)", "--timeout", "5")
            #expect(ContinuousClock.now - started < .seconds(2), "a frame of another epoch is a change")

            for line in ["set OSMATESKEY after", "echo %OSMATESKEY%-reset"] {
                try environment.run(environment.cli, "vm", "type", spec.name, line + "\n")
            }
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    Self.text(of: environment.console(of: spec)).contains("\nafter-reset")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(500))")
        }

        // ADR-0048: the person's pause holds the vCPUs; typing is refused with the reason, and the shell takes it
        // once the machine resumes.
        @Test(.timeLimit(.minutes(10)))
        func pausesAndResumes() async throws {
            let environment = try #require(environment)
            let (spec, work) = try await environment.makeFirmwareMachine(
                named: "uefi-pause", display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }
            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    Self.text(of: environment.console(of: spec)).hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1000))")

            try environment.run(environment.cli, "vm", "pause", spec.name)

            #expect(try environment.status(of: spec)?.state == .paused)
            let refused = environment.failure(["vm", "type", spec.name, "echo typedwhilepaused\n"])
            #expect(refused?.contains(PauseReason.person.description) == true, "\(String(describing: refused))")
            try environment.run(environment.cli, "vm", "resume", spec.name)
            #expect(try environment.status(of: spec)?.state == .running)
            for line in ["set OSMATESKEY resumed", "echo %OSMATESKEY%-typing"] {
                try environment.run(environment.cli, "vm", "type", spec.name, line + "\n")
            }
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    Self.text(of: environment.console(of: spec)).contains("\nresumed-typing")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(500))")
            #expect(!Self.text(of: environment.console(of: spec)).contains("typedwhilepaused"))

            // `vm stop` lifts the person's pause and asks as for a running machine (ADR-0049 as ADR-0048 amends it):
            // the firmware has no agent and ignores the press.
            let mark = try environment.lastEvent(of: spec)
            try environment.run(environment.cli, "vm", "pause", spec.name)
            try environment.run(environment.cli, "vm", "stop", spec.name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            let detail = try environment.status(of: spec)?.detail
            #expect(detail?.contains("did not shut down within 30 seconds") == true, "\(detail ?? "no detail")")
            #expect(try environment.event("stopping: Pressing the power button.", of: spec, after: mark) != nil)
            #expect(try environment.event("Turning the paused machine off.", of: spec, after: mark) == nil)
        }

        // ADR-0064: the state probe saves a small machine's vCPUs, GIC and guest counter with the engine's code in one
        // process and restores them in another, through Hypervisor.framework's GIC data, then through the GIC's
        // registers alone. Every register reads back as saved, and the guest takes the interrupts left pending and its
        // timers on a counter that went on from the save. A macOS update that takes away a register the engine saves,
        // SME, or the GIC's data fails it. On memory from hv_vm_allocate, its save and its restore's read leave the
        // pages it never wrote untouched (ADR-0097).
        @Test(.timeLimit(.minutes(5)))
        func restoresEveryRegisterAndTheGIC() throws {
            _ = try #require(environment)
            let probe = try #require(IntegrationEnvironment.stateProbe, "`make integration` builds the state probe")
            let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-state-probe-\(UUID())")
            defer { try? FileManager.default.removeItem(at: folder) }

            let save = try StateProbe.run(probe, "save", folder.path)
            Attachment.record(save.output, named: "state-probe-save.json")
            #expect(save.status == 0, "\(save.output)")
            let saved = try JSONDecoder().decode(StateProbe.SaveReport.self, from: Data(save.output.utf8))
            #expect(saved.failure == nil)
            #expect(saved.untouchedPagesRead == 0, "pages the probe never wrote, in memory after its save")
            #expect(saved.physicalTimer)
            #expect(saved.gicDataBytes != nil, "hv_gic_state_create gave no object")
            #expect(saved.refusedRegisters == (StateProbe.hasSME ? [] : StateProbe.smeRegisters))
            #expect((saved.streamingVectorLength != nil) == StateProbe.hasSME)
            for path in ["data", "registers"] {
                let restore = try StateProbe.run(probe, "restore", folder.path, path)
                Attachment.record(restore.output, named: "state-probe-restore-\(path).json")
                let report = try JSONDecoder().decode(StateProbe.RestoreReport.self, from: Data(restore.output.utf8))
                #expect(report.failure == nil, "\(report.failure ?? "")")
                #expect(report.usedPath == path)
                #expect(report.untouchedPagesRead == 0, "pages the probe never wrote, in memory after the read")
                #expect(report.memoryMatches)
                #expect(report.mismatches.isEmpty, "\(report.mismatches)")
                #expect(report.gicDataRestored == true)
                #expect(report.passed, "\(restore.output)")
                #expect(restore.status == 0)
            }
        }

        // hv_gic_reset keeps a vCPU's active priorities, which hide EDK2's timer unless power-on clears them.
        @Test(.timeLimit(.minutes(5)))
        func clearsTheActivePrioritiesAResetKeeps() throws {
            _ = try #require(environment)
            let probe = try #require(IntegrationEnvironment.stateProbe, "`make integration` builds the state probe")
            let reset = try StateProbe.run(probe, "reset")
            Attachment.record(reset.output, named: "state-probe-reset.json")
            let report = try JSONDecoder().decode(StateProbe.ResetReport.self, from: Data(reset.output.utf8))
            #expect(report.failure == nil, "\(report.failure ?? "")")
            #expect(
                report.cases.map { "\($0.priority) \($0.binaryPoint) \($0.powerOn) \($0.takesTheTimer)" } == [
                    "0x10 7 kept false", "0x80 7 kept false", "0xc0 7 kept false", "0xc0 0 kept true",
                    "0x10 7 engine true",
                ], "\(reset.output)")
            for item in report.cases {
                let name = "\(item.priority) at binary point \(item.binaryPoint), \(item.powerOn)"
                #expect(item.beforeReset.activePriorities != "0x0", "\(name)")
                #expect(
                    item.afterReset.activePriorities == item.beforeReset.activePriorities,
                    "\(name): hv_gic_reset now clears the CPU interface; update ADR-0018 and architecture.md")
                #expect(item.afterReset.activeInterrupts == "0x0", "\(name)")
                #expect(item.tookTimer == item.takesTheTimer, "\(name)")
                if item.powerOn == "engine" {
                    #expect(item.afterPowerOn == report.createdWith, "\(name)")
                }
            }
            #expect(report.passed && reset.status == 0, "\(reset.output)")
        }

        // Commands typed on the USB keyboard write a file on the NVMe disk; the display shows the shell.
        @Test(.timeLimit(.minutes(10)))
        func writesToAnNVMeDiskFromTheUSBKeyboard() async throws {
            let environment = try #require(environment)
            let disk = environment.workDirectory.appending(path: "uefi-disk-\(UUID().uuidString.prefix(8)).img")
            try environment.run(
                URL(filePath: "/usr/sbin/diskutil"), "image", "create", "blank", "--fs", "MS-DOS", "--size", "64m",
                "--volumeName", "UEFI", disk.path)
            defer { try? FileManager.default.removeItem(at: disk) }
            let (spec, work) = try await environment.makeFirmwareMachine(
                named: "uefi-devices", disks: [DiskSpec(image: disk)],
                display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let text = Self.text(of: environment.console(of: spec))
                    return text.contains("/NVMe(") && text.hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")

            // The typed lines hold %OSMATESKEY%, so only the file reads USB-typed. The text recognition read a lowercase
            // usb as ush on the shell's screen, below the virtio-fs device's mapping.
            for line in ["set OSMATESKEY USB", "echo %OSMATESKEY%-typed >a fs0:\\typed.txt", "type fs0:\\typed.txt"] {
                try environment.run(environment.cli, "vm", "type", spec.name, line + "\n")
            }
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    Self.text(of: environment.console(of: spec)).contains("\nUSB-typed")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(500))")

            let shown = try environment.screenText(of: spec.name)
            #expect(shown.contains("USB-typed"), "\(shown)")

            try environment.run(environment.cli, "vm", "stop", spec.name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            #expect(try Data(contentsOf: disk).firstRange(of: Data("USB-typed".utf8)) != nil)
        }

        // The firmware reads a file from a UDF disc in the USB DVD-ROM drive, which is on the fourth root hub port:
        // after the keyboard, the tablet and the serial port. Its shell then compares 4 MiB files, which it reads
        // through many Bulk-Only transfers: two equal ones, then one with a byte changed past its first MiB (ADR-0103).
        @Test(.timeLimit(.minutes(10)))
        func readsAnOpticalDiscFromItsUSBDrive() async throws {
            let environment = try #require(environment)
            // The image's URL has no slash at its end, which the worker's open would take as a folder's.
            let base = "uefi-disc-\(UUID().uuidString.prefix(8))"
            let contents = environment.workDirectory.appending(path: base, directoryHint: .isDirectory)
            let disc = environment.workDirectory.appending(path: "\(base).iso")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: contents) }
            defer { try? FileManager.default.removeItem(at: disc) }
            try Data("optical-disc-read\n".utf8).write(to: contents.appending(path: "hello.txt"))
            var random = [UInt8](repeating: 0, count: 4 << 20)
            random.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
            for name in ["a.bin", "b.bin"] {
                try Data(random).write(to: contents.appending(path: name))
            }
            let original = random[0x10_0005..<0x10_0009]
            random[0x10_0005] ^= 0xFF
            let changed = random[0x10_0005..<0x10_0009]
            try Data(random).write(to: contents.appending(path: "c.bin"))
            try environment.run(
                URL(filePath: "/usr/bin/hdiutil"), "makehybrid", "-quiet", "-ov", "-udf", "-udf-volume-name", "OSMATES",
                "-o", disc.path, contents.path)
            let (spec, work) = try await environment.makeFirmwareMachine(
                named: "uefi-disc", discDrives: [DiscDrive(disc: disc)],
                display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let text = Self.text(of: environment.console(of: spec))
                    return text.contains("/USB(0x3,0x0)/VenMedia(") && text.hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            try environment.run(environment.cli, "vm", "type", spec.name, "type fs0:\\hello.txt\n")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    Self.text(of: environment.console(of: spec)).contains("\noptical-disc-read")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(500))")
            try environment.run(environment.cli, "vm", "type", spec.name, "comp fs0:\\a.bin fs0:\\b.bin\n")
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    Self.text(of: environment.console(of: spec)).contains("[no differences encountered]")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1000))")
            try environment.run(environment.cli, "vm", "type", spec.name, "comp fs0:\\a.bin fs0:\\c.bin\n")
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    Self.text(of: environment.console(of: spec)).contains("[difference(s) encountered]")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1000))")
            // The shell's comp counts bytes from 1 (ShellPkg's Comp.c), so byte 0x100005 is at 00100006, followed by
            // the next three of each file.
            let compared = Self.text(of: environment.console(of: spec))
            let lines = compared.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            for (file, bytes) in [("File1: fs0:\\a.bin", original), ("File2: fs0:\\c.bin", changed)] {
                let expected = "00100006: " + bytes.map { String(format: "%02X", $0) }.joined(separator: " ") + " "
                let shown = lines.lastIndex(of: file).flatMap { $0 + 1 < lines.count ? lines[$0 + 1] : nil }
                #expect(
                    shown?.hasPrefix(expected) == true,
                    "\(file): \(shown ?? "no line"), not \(expected): \(compared.suffix(1000))")
            }
        }

        // The firmware's driver of the virtio GPU takes no display event, so a new size waits for an OS driver's start
        // (ADR-0044).
        @Test(.timeLimit(.minutes(10)))
        func aResizeInTheFirmwareWaitsForADriver() async throws {
            let environment = try #require(environment)
            let (spec, work) = try await environment.makeFirmwareMachine(
                named: "uefi-resize", display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    Self.text(of: environment.console(of: spec)).hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1000))")

            let resized = try environment.run(environment.cli, "vm", "resize", spec.name, "1600x1000")

            #expect(
                resized.hasPrefix("Unverified") && resized.contains("no display driver took the size"), "\(resized)")
            let refused = #expect(throws: CommandFailure.self) {
                try environment.run(environment.cli, "vm", "resize", spec.name, "1601x1000")
            }
            #expect(refused?.output.contains("in steps of 8") == true, "\(String(describing: refused))")
        }

        // EDK2 installs every SMBIOS structure of the engine, the caches' too (ADR-0076), and its own BIOS Information
        // (ADR-0039). Its release build drops a structure it rejects without a word, so the shell's listing is what tells.
        @Test(.timeLimit(.minutes(10)))
        func describesTheMachineWithSMBIOS() async throws {
            let environment = try #require(environment)
            let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(.edk2)
            let (spec, work) = try await environment.makeFirmwareMachine(
                named: "uefi-smbios", display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            func shows(_ marker: String) async throws -> Bool {
                try await environment.eventually(timeout: .seconds(60)) {
                    let text = Self.text(of: environment.console(of: spec))
                    return text.contains(marker) && text.hasSuffix("Shell> ")
                }
            }
            #expect(try await shows("Shell> "), "\(Self.text(of: environment.console(of: spec)).suffix(1000))")
            // One command at a time: the firmware's keyboard buffer is short while a command prints.
            for (command, marker) in [
                ("smbiosview -s", "Type=127"), ("smbiosview -t 1", "Family: "), ("smbiosview -t 0", "BIOS Version: "),
                ("smbiosview -t 4", "OSMates Virtual CPU"), ("smbiosview -t 7", "L2 Cache"),
            ] {
                try environment.run(environment.cli, "vm", "type", spec.name, command + "\n")
                #expect(try await shows(marker), "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            }
            let text = Self.text(of: environment.console(of: spec))

            let listed = text.matches(of: /Type=(\d{3}) +Handle=0x([0-9A-Fa-f]{4})/).map {
                "\($0.output.1) \($0.output.2.uppercased())"
            }
            #expect(listed.count == 13, "\(listed)")
            #expect(
                Set(listed.filter { !$0.hasPrefix("127") }) == [
                    "000 0000", "001 0100", "002 0200", "003 0300", "004 0400", "007 0700", "007 0701", "007 0702",
                    "016 1000", "017 1100", "019 1300", "032 2000",
                ], "\(listed)")
            for line in [
                "Manufacturer: OSMates", "ProductName: Virtual Machine Arm64", "Family: Virtual Machine",
                "SerialNumber: \(spec.id.smbiosSerialNumber)", "00000000: \(spec.id.smbiosWireDump)",
                "BIOS Version: \(firmware.version)", "Max Speed: 3072", "Current Speed: 3072",
            ] {
                #expect(text.contains(line), "\(line)")
            }
            // The processor's ID is the machine's MIDR_EL1 and then zero (ADR-0096).
            #expect(text.contains("00000000: 00 00 0F 61 00 00 00 00-"), "\(text.suffix(2000))")
        }

        // Ubuntu on the engine reads the processor its spec names: type 4 in the DMI table, and on every CPU the
        // MIDR_EL1 it was given, which Linux keeps in sysfs from each CPU's bring-up and its emulation of a process's
        // MRS reads live. A suspend and a resume from memory keep it, since the restore makes its vCPUs as a start
        // does and the saved state's MIDR_EL1 is checked against them (ADR-0096, ADR-0064).
        @Test(.timeLimit(.minutes(15)))
        func keepsTheProcessorItIsGiven() async throws {
            let environment = try #require(environment)
            let processor = ProcessorModel(
                manufacturer: "OSMates Test", name: "Engine Test CPU", clockSpeed: 2468, midr: 0x610F_0001)
            let work = environment.workDirectory.appending(
                path: "engine-processor-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            let place = work.appending(path: "suspended", directoryHint: .isDirectory)
            let (spec, files) = try await environment.startEngineLinux(
                named: "engine-processor", running: Self.processorProbe, network: nil, cpuCount: 2, files: work,
                suspension: place, processor: processor)
            defer { remove(files) }
            defer { environment.stop(spec) }
            defer {
                if (try? environment.status(of: spec)?.state) == .suspended {
                    _ = try? environment.run(environment.cli, "vm", "stop", spec.id.description, "--discard")
                }
            }
            func readings() -> [MIDRReading] { MIDRReading.all(in: Self.text(of: environment.console(of: spec))) }
            let given = "0x00000000610f0001"

            try #require(
                try await environment.eventually(timeout: .seconds(300)) { Set(readings().map(\.cpu)).count == 2 },
                "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
            let console = Self.text(of: environment.console(of: spec))
            Attachment.record(console, named: "\(spec.name)-console.txt")
            let before = readings()
            #expect(before.allSatisfy { $0.sysfs == given && $0.live == given }, "\(before)")
            let dmi = try #require(console.firstMatch(of: /OSMATES-DMI ([A-Za-z0-9+\/=]+)/), "\(console.suffix(3000))")
            let blob = try #require(Data(base64Encoded: String(dmi.1)))
            let table = try #require(SMBIOSProcessor(tables: [UInt8](blob)), "type 4 in the DMI table")
            #expect(
                table
                    == SMBIOSProcessor(
                        manufacturer: "OSMates Test", version: "Engine Test CPU", processorID: 0x610F_0001,
                        maxSpeed: 2468, currentSpeed: 2468))

            let suspended = try environment.run(environment.cli, "vm", "suspend", spec.id.description)
            #expect(suspended.contains("Suspended \(spec.name)"), "\(suspended)")
            let last = try #require(readings().last)
            let specFile = work.appending(path: "spec.json")
            var resuming = spec
            resuming.savedState = .suspension
            try JSONEncoder().encode(resuming).write(to: specFile)
            let mark = try environment.lastEvent(of: spec)
            try environment.run(environment.cli, "vm", "start", specFile.path)
            try #require(
                try await environment.eventually(timeout: .seconds(120)) {
                    Set(readings().filter { $0.tick > last.tick + 1 }.map(\.cpu)).count == 2
                }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
            #expect(try environment.event("resumed from memory saved", of: spec, after: mark) != nil)
            let after = readings().filter { $0.tick > last.tick + 1 }
            #expect(after.allSatisfy { $0.boot == last.boot }, "resumed, not booted: \(after)")
            #expect(after.allSatisfy { $0.live == given }, "\(after)")
        }

        // Once the system runs: the DMI table, then every 2 seconds each CPU's MIDR_EL1 from sysfs and read live by a
        // process pinned to that CPU, whose `mrs x0, midr_el1; ret` the kernel answers with the CPU's register.
        static let processorProbe = #"""
            systemctl is-system-running --wait > /dev/null 2>&1
            cat > /usr/local/bin/osmates-midr <<'PY'
            import ctypes, mmap, os, sys
            code = bytes.fromhex("000038d5c0035fd6")
            page = mmap.mmap(-1, mmap.PAGESIZE, prot=mmap.PROT_READ | mmap.PROT_WRITE | mmap.PROT_EXEC)
            page.write(code)
            address = ctypes.addressof(ctypes.c_char.from_buffer(page))
            ctypes.CDLL("libgcc_s.so.1").__clear_cache(ctypes.c_void_p(address), ctypes.c_void_p(address + len(code)))
            read = ctypes.CFUNCTYPE(ctypes.c_uint64)(address)
            for cpu in sys.argv[1:]:
                os.sched_setaffinity(0, {int(cpu)})
                print(cpu, "0x%016x" % read())
            PY
            echo "OSMATES-DMI $(base64 -w0 /sys/firmware/dmi/tables/DMI)" > /dev/ttyAMA0
            boot=$(cat /proc/sys/kernel/random/boot_id)
            cpus=$(seq 0 $(($(nproc --all) - 1)))
            tick=0
            while true; do
              tick=$((tick + 1))
              live=$(python3 /usr/local/bin/osmates-midr $cpus 2>&1 | tr '\n' ';')
              for cpu in $cpus; do
                sysfs=$(cat /sys/devices/system/cpu/cpu$cpu/regs/identification/midr_el1 2>/dev/null || echo none)
                value=$(echo "$live" | tr ';' '\n' | awk -v cpu=$cpu '$1 == cpu { print $2 }')
                echo "OSMATES-MIDR $tick $boot $cpu $sysfs ${value:-none:$live}" > /dev/ttyAMA0
              done
              sleep 2
            done
            """#

        struct MIDRReading: CustomStringConvertible {
            var tick: Int
            var boot: String
            var cpu: Int
            var sysfs: String
            var live: String

            static func all(in console: String) -> [MIDRReading] {
                console.matches(of: /OSMATES-MIDR (\d+) (\S+) (\d+) (\S+) ([^\n]+)/).compactMap {
                    guard let tick = Int($0.output.1), let cpu = Int($0.output.3) else { return nil }
                    return MIDRReading(
                        tick: tick, boot: String($0.output.2), cpu: cpu, sysfs: String($0.output.4),
                        live: String($0.output.5))
                }
            }

            var description: String { "\(tick) cpu\(cpu) \(sysfs) \(live)" }
        }

        // Ubuntu takes an address from vmnet through the virtio-net device with its own driver, reaches its gateway,
        // and downloads from a server in the test process at the gateway's address. Frames larger than the MTU
        // arrive: vmnet coalesces the host's TCP, and the device passes such frames to a driver that takes TSO
        // (ADR-0042). What it downloads and uploads arrives unchanged. A cloud-init seed has it say all that on the
        // serial console.
        @Test(.timeLimit(.minutes(15)))
        func joinsItsNetworkThroughVirtioNet() async throws {
            let environment = try #require(environment)
            let server = try ByteServer(size: 512 << 20)
            defer { server.stop() }
            let address = try #require(MACAddress("02:05:a7:de:00:ee"))
            // agetty hangs up the serial port when it starts, which voids what the probe has open there, so each line
            // opens it again.
            let probe = """
                {
                gateway=$(ip route | awk '/^default/ { print $3 }')
                interface=$(ip route | awk '/^default/ { print $5 }')
                echo NETPROBE-BEGIN
                ip -br link
                ip -br addr
                echo driver=$(basename $(readlink /sys/class/net/$interface/device/driver))
                ping -c 1 -W 5 $gateway
                echo download=$(curl -s -o /dev/null -w '%{size_download} %{speed_download}' http://$gateway:\(server.port)/)
                echo frames=$(cat /sys/class/net/$interface/statistics/rx_bytes) \
                $(cat /sys/class/net/$interface/statistics/rx_packets)
                echo received=$(curl -s -w '%{stderr}%{size_download} %{exitcode}' http://$gateway:\(server.port)/ \\
                  2> /tmp/received | sha256sum | cut -d ' ' -f 1) $(cat /tmp/received)
                head -c 268435456 /dev/urandom > /tmp/upload
                echo sent=$(sha256sum /tmp/upload | cut -d ' ' -f 1)
                curl -s -T /tmp/upload http://$gateway:\(server.port)/
                echo NETPROBE-END
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-network", running: probe, network: .nat(macAddress: address))
            defer { remove(files) }
            defer { environment.stop(spec) }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("NETPROBE-END")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let console = Self.text(of: environment.console(of: spec))
            let report = console.split(separator: "NETPROBE-BEGIN").last.map(String.init) ?? ""
            #expect(report.contains(/en\w+ +UP +02:05:a7:de:00:ee/), "the spec's address: \(report)")
            #expect(report.contains(/en\w+ +UP +192\.168\.\d+\.\d+\/24/), "one of vmnet's: \(report)")
            #expect(report.contains("driver=virtio_net"), "\(report)")
            #expect(report.contains("1 received"), "\(report)")
            let download = try #require(report.firstMatch(of: /download=(\d+) (\d+)/), "\(report)")
            #expect(Int(download.1) == server.size)
            print("Ubuntu downloaded at \(Int(download.2) ?? 0) bytes a second.")
            let frames = try #require(report.firstMatch(of: /frames=(\d+) (\d+)/), "\(report)")
            let (bytes, count) = (Int(frames.1) ?? 0, max(Int(frames.2) ?? 1, 1))
            #expect(bytes / count > 1514, "\(bytes) bytes in \(count) frames")
            // A short transfer and a changed byte both change the hash; the length and curl's exit code tell which.
            let received = try #require(report.firstMatch(of: /received=([0-9a-f]{64}) (\d+) (\d+)/), "\(report)")
            #expect(
                Int(received.2) == server.size && received.3 == "0", "\(received.2) bytes, curl exited \(received.3)")
            #expect(String(received.1) == ByteServer.sha256(ofFirst: server.size))
            let sent = try #require(report.firstMatch(of: /sent=([0-9a-f]{64})/), "\(report)")
            #expect(server.uploads.withLock { $0 } == [ByteServer.Upload(length: 256 << 20, sha256: String(sent.1))])
        }

        // ADR-0057: Ubuntu's and Debian's kernels see the IDs of the table, which the test spells itself. Every PCI
        // function, the host bridge too, has OSMates' subsystem 1af4:1101 beside QEMU's and VIRTIO's device IDs; the USB
        // devices have pid.codes' test IDs and their product strings; the NVMe subsystem NQN has the UUID form; the
        // drive's T10 vendor is OSMates. A cloud-init seed has the guest say them on the serial console. Debian's cloud
        // kernel has no xHCI driver, so only Ubuntu sees the USB devices.
        @Test(.timeLimit(.minutes(15)), arguments: [("ubuntu-26.04", true), ("debian-13", false)])
        func carriesItsOwnDeviceIDs(image: String, hasUSB: Bool) async throws {
            let environment = try #require(environment)
            let base = "ids-\(UUID().uuidString.prefix(8))"
            let folder = environment.workDirectory.appending(path: base, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let disc = environment.workDirectory.appending(path: "\(base).iso")
            try environment.run(
                URL(filePath: "/usr/bin/hdiutil"), "makehybrid", "-quiet", "-ov", "-iso", "-joliet", "-o", disc.path,
                folder.path)
            // serial-getty's start writes escape sequences to the console, and its agetty flushes the console's output
            // queue, which drops a line written meanwhile; the probe's lines go out once it has stopped.
            let probe = """
                systemctl mask --runtime --now serial-getty@ttyAMA0.service
                {
                echo IDPROBE-BEGIN
                echo kernel $(uname -r)
                for device in /sys/bus/pci/devices/*; do
                  echo pci $(cat $device/vendor $device/device $device/subsystem_vendor $device/subsystem_device)
                done
                for device in /sys/bus/usb/devices/*; do
                  [ -f $device/idVendor ] && echo usb $(cat $device/idVendor):$(cat $device/idProduct) $(cat $device/product)
                done
                echo subsysnqn $(cat /sys/class/nvme/nvme0/subsysnqn)
                echo sr0 $(cat /sys/block/sr0/device/vendor)
                echo IDPROBE-END
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-ids", image: image, display: DisplaySpec(width: 1280, height: 800), running: probe,
                network: .nat(macAddress: try #require(MACAddress("02:05:a7:de:00:ef"))),
                discDrives: [DiscDrive(disc: disc)])
            defer { remove(files + [folder, disc]) }
            defer { environment.stop(spec) }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("IDPROBE-END")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let console = Self.text(of: environment.console(of: spec))
            Attachment.record(console, named: "\(spec.name)-console.txt")
            let report = (console.split(separator: "IDPROBE-BEGIN").last ?? "").split(separator: "\n").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            print("\(image) on the engine: \(report.filter { $0.hasPrefix("kernel") || $0.hasPrefix("subsysnqn") })")
            let functions = report.filter { $0.hasPrefix("pci ") }.map { $0.dropFirst(4).split(separator: " ") }
            #expect(
                functions.map { "\($0[0]):\($0[1])" }.sorted() == [
                    "0x1af4:0x1041", "0x1af4:0x1050", "0x1af4:0x1053", "0x1af4:0x105a", "0x1b36:0x0008",
                    "0x1b36:0x000c", "0x1b36:0x000d", "0x1b36:0x0010", "0x1b36:0x0010",
                ], "\(report)")
            #expect(functions.allSatisfy { $0.count == 4 && $0[2] == "0x1af4" && $0[3] == "0x1101" }, "\(report)")
            let qualifiedName = /subsysnqn nqn\.2014-08\.org\.nvmexpress:uuid:[0-9a-f-]{36}/
            #expect(report.contains { $0.wholeMatch(of: qualifiedName) != nil }, "\(report)")
            guard hasUSB else { return }
            #expect(
                Set(report.filter { $0.hasPrefix("usb 1209:") }) == [
                    "usb 1209:0001 OSMates USB Keyboard", "usb 1209:0002 OSMates USB Tablet",
                    "usb 1209:0003 OSMates DVD-ROM Drive", "usb 1209:0004 OSMates Audio",
                    "usb 1209:0005 OSMates Serial Port", "usb 1209:0006 OSMates USB Mouse",
                ], "\(report)")
            #expect(report.contains("sr0 OSMates"), "\(report)")
        }

        // ADR-0152: Ubuntu's udev sees a disc go in the second of two empty drives, asks the drive to eject when the Mac's
        // eject comes as a request, which it answers, and ejects one itself, which the Mac records; drive 1 stays empty
        // throughout and the seed stays a read-only disk. Debian's cloud kernel, without xHCI, is not asked.
        @Test(.timeLimit(.minutes(15)))
        func changesDiscsWhileUbuntuRuns() async throws {
            let environment = try #require(environment)
            let folder = environment.workDirectory.appending(
                path: "discs-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let disc = try environment.discImage(labelled: "OSMDISC1", in: folder)
            let probe = """
                systemctl mask --runtime --now serial-getty@ttyAMA0.service
                say() { printf '%s\\n' "$1" > /dev/ttyAMA0; }
                udevadm monitor --udev --property --subsystem-match=block | while IFS= read -r line; do
                  case "$line" in UDEV*|ID_FS_LABEL=*|DISK_EJECT_REQUEST*|DISK_MEDIA_CHANGE*) say "UDEV $line";; esac
                done &
                say "DISCPROBE-READY $(lsblk -dna -o NAME,TYPE | awk '$2 == "rom" { print $1 }' | tr '\\n' ' ')"
                until blkid -L OSMDISC1 > /dev/null 2>&1; do sleep 0.5; done
                d=$(blkid -L OSMDISC1); say "DISCPROBE-DEVICE $d"
                mkdir -p /mnt/disc && mount -o ro "$d" /mnt/disc && say "READ $(cat /mnt/disc/hello.txt)"
                umount /mnt/disc; say DISCPROBE-UNMOUNTED
                while blkid -L OSMDISC1 > /dev/null 2>&1; do sleep 0.5; done; say DISCPROBE-EMPTY
                until blkid -L OSMDISC1 > /dev/null 2>&1; do sleep 0.5; done; sleep 2
                eject "$(blkid -L OSMDISC1)"; say "DISCPROBE-EJECTED $?"
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-discs", running: probe,
                network: .nat(macAddress: try #require(MACAddress("02:05:a7:de:00:ee"))),
                discDrives: [DiscDrive(), DiscDrive()])
            defer { remove(files + [folder]) }
            defer { environment.stop(spec) }
            func console() -> String { Self.text(of: environment.console(of: spec)) }
            func drives() throws -> [String?] {
                try environment.info(of: spec.id.description).discDrives?.map { $0.disc?.lastPathComponent } ?? []
            }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) { console().contains("DISCPROBE-READY") },
                "\(console().suffix(2000))")
            let ready = console().matches(of: /DISCPROBE-READY ([^\n]*)/).last.map { String($0.1) } ?? ""
            #expect(ready.split(separator: " ").count == 2, "both drives, and the seed is no drive: \(ready)")
            let inserted = ContinuousClock.now
            try environment.run(environment.cli, "vm", "disc", "insert", spec.name, disc.path, "--drive", "2")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) { console().contains("ID_FS_LABEL=OSMDISC1") },
                "\(console().suffix(1000))")
            print("Ubuntu saw OSMDISC1 \(ContinuousClock.now - inserted) after the insert into drive 2.")
            #expect(try drives() == [nil, "osmdisc1.iso"])
            #expect(
                try await environment.eventually(timeout: .seconds(20)) { console().contains("READ OSMDISC1 hello") })
            #expect(
                try await environment.eventually(timeout: .seconds(20)) { console().contains("DISCPROBE-UNMOUNTED") })

            let asked = ContinuousClock.now
            try environment.run(environment.cli, "vm", "disc", "eject", spec.name, "--drive", "2")
            #expect(ContinuousClock.now - asked < .seconds(10), "udev answered the request")
            #expect(console().contains("DISK_EJECT_REQUEST"), "\(console().suffix(1000))")
            #expect(try await environment.eventually(timeout: .seconds(10)) { console().contains("DISCPROBE-EMPTY") })
            #expect(try drives() == [nil, nil])

            try environment.run(environment.cli, "vm", "disc", "insert", spec.name, disc.path, "--drive", "2")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) { console().contains("DISCPROBE-EJECTED 0") })
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try environment.events(of: spec).contains {
                        $0.contains("the guest ejected osmdisc1.iso from disc drive 2")
                    }
                })
            #expect(try drives() == [nil, nil])
        }

        // A daemon restart moves a machine on a shared network to the network the new daemon makes: the device's link
        // goes down and up, and Ubuntu takes an address there and reaches its new gateway (ADR-0010, ADR-0042).
        @Test(.timeLimit(.minutes(15)))
        func movesToTheNewNetworkAfterTheDaemonRestarts() async throws {
            let environment = try #require(environment)
            let probe = """
                while true; do
                  interface=$(ip route | awk '/^default/ { print $5 }')
                  gateway=$(ip route | awk '/^default/ { print $3 }')
                  address=$(ip -4 -br addr show dev "$interface" 2> /dev/null | awk '{ print $3 }')
                  if ping -c 1 -W 1 "$gateway" > /dev/null 2>&1; then state=reachable; else state=unreachable; fi
                  echo "NETSTATE ${address:-none} $state" > /dev/ttyAMA0
                  sleep 2
                done
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-moving", running: probe,
                network: .vmnet(
                    network: NetworkSpec(name: "integration-engine-restart"), ownership: .daemon,
                    macAddress: .randomLocallyAdministered()))
            defer { remove(files) }
            defer { environment.stop(spec) }
            func states() -> [(address: String, reachable: Bool)] {
                Self.text(of: environment.console(of: spec)).matches(of: /NETSTATE (\S+) (\w+)/).map {
                    (String($0.1), $0.2 == "reachable")
                }
            }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) { states().last?.reachable == true },
                "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let before = states().count

            try environment.killDaemon()

            // Unreachable while the network is gone and the link down, then reachable on the new one.
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    let after = states().dropFirst(before)
                    guard let lost = after.firstIndex(where: { !$0.reachable }) else { return false }
                    return after[lost...].contains { $0.reachable && $0.address != "none" }
                }, "\(states().suffix(20))")
            #expect(
                try environment.status(of: spec)?.detail == "Joined a new shared network after osmatesd restarted.")
        }

        // Ubuntu mounts the virtio-fs device with its own client, which sends what virtiofs.exe does and BATCH_FORGET
        // and FSYNC besides: one folder per share under the root, a file round trips, a read-only share refuses a
        // write, a link to a Mac folder outside the shares shows as a link whose target the guest resolves in its own
        // file system, where the Mac's path leads nowhere, and a share added while it runs appears (ADR-0043).
        @Test(.timeLimit(.minutes(15)))
        func servesSharesThroughVirtioFS() async throws {
            let environment = try #require(environment)
            let folders = environment.workDirectory.appending(
                path: "shares-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            let (work, docs, live, outside) = (
                folders.appending(path: "work"), folders.appending(path: "docs"), folders.appending(path: "live"),
                folders.appending(path: "outside")
            )
            for folder in [work, docs, live, outside] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            defer { remove([folders]) }
            try Data("from the Mac\n".utf8).write(to: work.appending(path: "hello.txt"))
            try Data("read only\n".utf8).write(to: docs.appending(path: "kept.txt"))
            try Data("live\n".utf8).write(to: live.appending(path: "marker.txt"))
            try Data("host only\n".utf8).write(to: outside.appending(path: "secret.txt"))
            try FileManager.default.createSymbolicLink(
                atPath: work.appending(path: "out").path(percentEncoded: false),
                withDestinationPath: outside.path(percentEncoded: false))
            let probe = """
                {
                modprobe virtiofs
                mkdir -p /mnt/shares
                mount -t virtiofs osmates /mnt/shares && echo mounted
                echo SHAREPROBE-BEGIN
                echo root=$(ls /mnt/shares | tr '\\n' ' ')
                echo hello=$(cat /mnt/shares/work/hello.txt)
                head -c 67108864 /dev/urandom > /mnt/shares/work/written.bin && sync
                echo written=$(sha256sum /mnt/shares/work/written.bin | cut -d ' ' -f 1)
                mv /mnt/shares/work/written.bin /mnt/shares/work/moved.bin && echo renamed
                echo x > /mnt/shares/docs/no.txt || echo read-only-refused
                echo link=$(stat -c %F /mnt/shares/work/out):$(readlink /mnt/shares/work/out)
                cat /mnt/shares/work/out/secret.txt > /dev/null 2>&1 || echo link-not-followed
                for second in $(seq 1 120); do
                  if [ -f /mnt/shares/live/marker.txt ]; then echo live=$(cat /mnt/shares/live/marker.txt); break; fi
                  sleep 1
                done
                echo SHAREPROBE-END
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-shares", running: probe, network: .nat(macAddress: .randomLocallyAdministered()),
                shares: [
                    SharedFolder(name: "work", folder: work), SharedFolder(name: "docs", folder: docs, readOnly: true),
                ])
            defer { remove(files) }
            defer { environment.stop(spec) }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("SHAREPROBE-BEGIN")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            try environment.run(
                environment.cli, "vm", "set", spec.name, "--share", "live=\(live.path(percentEncoded: false))")
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    environment.console(of: spec).contains("SHAREPROBE-END")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let console = Self.text(of: environment.console(of: spec))
            let report = console.split(separator: "SHAREPROBE-BEGIN").last.map(String.init) ?? ""
            #expect(report.contains("root=docs work"), "\(report)")
            #expect(report.contains("hello=from the Mac"), "\(report)")
            let written = try #require(report.firstMatch(of: /written=([0-9a-f]{64})/), "\(report)")
            let moved = try Data(contentsOf: work.appending(path: "moved.bin"))
            #expect(SHA256.hash(data: moved).map { String(format: "%02x", $0) }.joined() == String(written.1))
            #expect(report.contains("renamed") && report.contains("read-only-refused"), "\(report)")
            #expect(!FileManager.default.fileExists(atPath: docs.appending(path: "no.txt").path(percentEncoded: false)))
            #expect(report.contains("link=symbolic link:\(outside.path(percentEncoded: false))"), "\(report)")
            #expect(report.contains("link-not-followed"), "\(report)")
            #expect(report.contains("live=live"), "\(report)")
        }

        // Ubuntu reads its clock as the Mac's UTC (ADR-0065). It binds the battery and the AC adapter with its own
        // drivers and names them BAT0 and ADP0, with the Mac's charge and power, or sees neither on a Mac without a
        // battery. With OSMATES_PULL_ADAPTER, ADP0's change uevent, which only the selector's notification makes,
        // follows the pull within 5 seconds, and the plug going back in during the person's pause within 5 seconds of
        // the resume (ADR-0050).
        @Test(.timeLimit(.minutes(15)))
        func reportsTheMacsBattery() async throws {
            let environment = try #require(environment)
            let probe = """
                {
                echo POWERPROBE-BEGIN
                echo "RTC $(cat /sys/class/rtc/rtc0/since_epoch)"
                ls /sys/class/power_supply
                cat /sys/class/power_supply/*/uevent
                grep -E '^CONFIG_ACPI_(AC|BATTERY)=' /boot/config-$(uname -r)
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                udevadm monitor --kernel --subsystem-match=power_supply 2>&1 | while IFS= read -r line; do
                  printf '%s\\n' "$line" > /dev/ttyAMA0
                  [ "$line" = "KERNEL - the kernel uevent" ] && touch /run/osmates-power-monitor
                done &
                until [ -e /run/osmates-power-monitor ]; do sleep 0.1; done
                echo POWERPROBE-END > /dev/ttyAMA0
                previous=
                while true; do
                  online=$(cat /sys/class/power_supply/ADP0/online 2> /dev/null)
                  status=$(cat /sys/class/power_supply/BAT0/status 2> /dev/null)
                  capacity=$(cat /sys/class/power_supply/BAT0/capacity 2> /dev/null)
                  state="$online $status $capacity"
                  if [ "$state" != "$previous" ]; then echo "POWERSTATE $state" > /dev/ttyAMA0; previous=$state; fi
                  sleep 0.25
                done
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-battery", running: probe, network: nil)
            defer { remove(files) }
            defer { environment.stop(spec) }
            func console() -> String { Self.text(of: environment.console(of: spec)) }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) { console().contains("POWERPROBE-END") },
                "\(console().suffix(2000))")
            let seen = Date.now.timeIntervalSince1970
            let report =
                console().split(separator: "POWERPROBE-BEGIN").last?.split(separator: "POWERPROBE-END").first
                .map(String.init) ?? ""
            // Linux reads the clock's count through rtc-efi as UTC, which the engine counts (ADR-0065).
            let rtc = try #require(report.firstMatch(of: /RTC (\d+)/).flatMap { Double($0.1) }, "\(report)")
            print("Ubuntu's RTC is \(rtc - seen) s from the Mac's clock.")
            #expect(abs(rtc - seen) <= 10, "RTC \(rtc), the Mac's \(seen)")
            #expect(
                report.contains(/CONFIG_ACPI_AC=[ym]/) && report.contains(/CONFIG_ACPI_BATTERY=[ym]/), "\(report)")
            guard let battery = HostPowerSource().battery() else {
                #expect(!report.contains("POWER_SUPPLY_NAME="), "\(report)")
                return
            }
            var supplies: [String: [String: String]] = [:]
            var supply = ""
            for match in report.matches(of: /POWER_SUPPLY_(\w+)=(.*)/) {
                if match.1 == "NAME" { supply = String(match.2) }
                supplies[supply, default: [:]][String(match.1)] = String(match.2)
            }
            let charged = battery.isCharging ? ["Charging"] : ["Full", "Not charging"]
            let expected = [
                "PRESENT": "1", "ENERGY_FULL_DESIGN": "10000000", "MANUFACTURER": "OSMates",
                "MODEL_NAME": "OSMates Virtual Battery", "SERIAL_NUMBER": spec.id.deviceSerial(of: "battery/0"),
            ]
            let bat0 = supplies["BAT0"] ?? [:]
            for (key, value) in expected {
                #expect(bat0[key] == value, "\(key): \(bat0)")
            }
            let capacity = try #require(bat0["CAPACITY"].flatMap { Int($0) }, "\(bat0)")
            #expect(abs(capacity - battery.charge) <= 1, "the Mac's \(battery.charge)%: \(bat0)")
            #expect(
                (battery.isOnExternalPower ? charged : ["Discharging"]).contains(bat0["STATUS"] ?? ""), "\(bat0)")
            #expect(supplies["ADP0"]?["ONLINE"] == (battery.isOnExternalPower ? "1" : "0"), "\(supplies)")

            guard IntegrationEnvironment.pullsAdapter else { return }
            try #require(battery.isOnExternalPower, "The adapter is to be in when the test starts.")
            // Whole lines: the last may still be coming.
            func lines() -> ArraySlice<Substring> {
                console().split(separator: "\n", omittingEmptySubsequences: false).dropLast()
            }
            func notified(_ line: Substring) -> Bool { line.contains(#/ change +\S+/ADP0 \(power_supply\)/#) }
            // The console is read every 100 ms.
            func shows(after count: Int, _ line: (Substring) -> Bool) async throws -> ContinuousClock.Instant? {
                let deadline = ContinuousClock.now + .seconds(30)
                while ContinuousClock.now < deadline {
                    if lines().dropFirst(count).contains(where: line) { return .now }
                    try await Task.sleep(for: .milliseconds(100))
                }
                return nil
            }
            func follows(_ state: String, after count: Int, since start: ContinuousClock.Instant, _ event: String)
                async throws
            {
                let change = try #require(try await shows(after: count, notified), "\(lines().suffix(10))")
                let shown = try #require(
                    try await shows(after: count) { $0.hasPrefix(state) }, "\(lines().suffix(10))")
                print("ADP0 changed \(change - start) and showed \"\(state)\" \(shown - start) after \(event).")
                #expect(change - start < .seconds(5))
                #expect(shown - start < .seconds(5))
            }

            var count = lines().count
            let (pulled, _) = try await IntegrationEnvironment.awaitAdapter(online: false)
            try await follows("POWERSTATE 0 Discharging", after: count, since: pulled, "macOS saw the pull")

            try environment.run(environment.cli, "vm", "pause", spec.name)
            count = lines().count
            _ = try await IntegrationEnvironment.awaitAdapter(online: true)
            // The worker hears macOS too, and raises the events while the vCPUs are held.
            try await Task.sleep(for: .seconds(2))
            #expect(try environment.status(of: spec)?.state == .paused)
            #expect(!lines().dropFirst(count).contains(where: notified), "\(lines().suffix(10))")
            let resumed = ContinuousClock.now
            try environment.run(environment.cli, "vm", "resume", spec.name)
            try await follows("POWERSTATE 1 ", after: count, since: resumed, "the resume")
        }

        // The machine pauses twice past Linux's I/O timeout as its volume fills, and goes on intact (ADR-0046).
        @Test(.timeLimit(.minutes(10)))
        func pausesWhileTheHostDiskIsFull() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let volume = try ImageVolume.attach(
                size: "2g", named: "osmates-full-\(unique)",
                at: environment.workDirectory.appending(path: "full-\(unique).dmg"))
            defer { volume.eject() }
            let files = volume.mountPoint.appending(path: "machine", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            let region = 64 << 20
            // 2 GiB, sparse but for 256 MiB of pattern A that the host wrote and synced, and a clone of it.
            let base = volume.mountPoint.appending(path: "base.img")
            FileManager.default.createFile(atPath: base.path, contents: nil)
            let handle = try FileHandle(forWritingTo: base)
            try handle.truncate(atOffset: 2 << 30)
            // truncate(atOffset:) leaves the file pointer at the new end.
            try handle.seek(toOffset: 0)
            for _ in 0..<(4 * region >> 20) {
                try handle.write(contentsOf: Data(repeating: 0x41, count: 1 << 20))
            }
            try handle.synchronize()
            try handle.close()
            let data = volume.mountPoint.appending(path: "data.img")
            #expect(copyfile(base.path, data.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0)
            // Four CPUs overwrite the cloned blocks of the data disk, OSMATES2, then one writes into holes at 1 GiB.
            let probe = """
                for controller in /sys/class/nvme/nvme*; do
                  [ "$(tr -d ' ' < $controller/serial)" = OSMATES2 ] && disk=$(basename $controller)
                done
                {
                echo FULLPROBE-BEGIN $disk
                dmesg | grep "$disk: .*default/read/poll queues"
                echo UPTIME-BEGIN $(cut -d' ' -f1 /proc/uptime)
                for i in 0 1 2 3; do
                  taskset -c $i sh -c "yes osmates-$i | head -c 64M | dd of=/dev/${disk}n1 bs=1M seek=$((i * 64)) \\
                    iflag=fullblock oflag=direct conv=fsync status=none" &
                done
                wait
                echo REGIONS $(cut -d' ' -f1 /proc/uptime)
                yes osmates-tail | head -c 512M | dd of=/dev/${disk}n1 bs=1M seek=1024 iflag=fullblock oflag=direct \\
                  conv=fsync status=none
                echo timeouts=$(dmesg | grep -c 'nvme.*timeout')
                echo DONE
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                """
            let (spec, removable) = try await environment.startEngineLinux(
                named: "uefi-full", running: probe, network: .nat(macAddress: .randomLocallyAdministered()),
                cpuCount: 4,
                files: files,
                dataDisks: [DiskSpec(image: data)]
            ) {
                // Room for the boot, and little more: 300 MiB here, 100 MiB left.
                let first = try volume.fill("filler1", bytes: 300 << 20)
                let second = try volume.fill("filler2", bytes: max(0, volume.freeSpace - (100 << 20)))
                return [first, second]
            }
            defer { remove(removable) }
            defer { environment.stop(spec) }
            let fillers = removable.suffix(2)
            func console() -> String { Self.text(of: environment.console(of: spec)) }
            func state() -> VirtualMachineState? { try? environment.status(of: spec)?.state }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) { console().contains("UPTIME-BEGIN") },
                "\(console().suffix(2000))")
            let begun = ContinuousClock.now
            #expect(
                try await environment.eventually(timeout: .seconds(120)) { state() == .paused },
                "\(console().suffix(2000))")
            let detail = try environment.status(of: spec)?.detail ?? ""
            #expect(detail.contains(data.path) && detail.contains("is full"), "\(detail)")
            try await Task.sleep(for: .seconds(40))
            #expect(state() == .paused)
            #expect(!console().contains("REGIONS"))
            try FileManager.default.removeItem(at: fillers[fillers.startIndex])
            #expect(
                try await environment.eventually(timeout: .seconds(120)) { console().contains("REGIONS") },
                "\(console().suffix(2000))")
            let host = ContinuousClock.now - begun
            #expect(
                try await environment.eventually(timeout: .seconds(120)) { state() == .paused },
                "the writes into holes")
            try FileManager.default.removeItem(at: fillers[fillers.startIndex + 1])
            #expect(
                try await environment.eventually(timeout: .seconds(180)) { console().contains("DONE") },
                "\(console().suffix(2000))")
            #expect(state() == .running)

            let report = console().split(separator: "FULLPROBE-BEGIN").last.map(String.init) ?? ""
            #expect(report.contains("4/0/0 default/read/poll queues"), "\(report)")
            #expect(report.contains("timeouts=0"), "\(report)")
            // The console is read once a second, so the host's time is within a second or two of the guest's lines.
            let start = report.firstMatch(of: /UPTIME-BEGIN ([0-9.]+)/).flatMap { Double($0.1) }
            let end = report.firstMatch(of: /REGIONS ([0-9.]+)/).flatMap { Double($0.1) }
            let guest = try #require(end) - (try #require(start))
            #expect(
                host - .seconds(guest) >= .seconds(30),
                "the guest counted \(guest) s of the host's \(host) across a pause of 40 s or more")
            #expect(try !environment.events(of: spec.id.description).contains { $0.contains("failed") })
            for index in 0..<4 {
                #expect(
                    try Self.file(data, holds: "osmates-\(index)\n", at: index * region, count: region),
                    "region \(index)")
            }
            #expect(try Self.file(data, holds: "osmates-tail\n", at: 1 << 30, count: 512 << 20))
            #expect(try Self.file(base, holds: "A", at: 0, count: 4 * region), "the clone's source is unchanged")
        }

        // A guest kernel that panics and stays down turns its machine off as failed, with the panic, within 10 seconds
        // of the panic's line on the console (ADR-0073).
        @Test(.timeLimit(.minutes(10)))
        func stopsAMachineWhoseKernelPanics() async throws {
            let environment = try #require(environment)
            let probe = """
                systemctl is-system-running --wait > /dev/null 2>&1
                echo PANICPROBE-READY > /dev/ttyAMA0
                sleep 2
                echo 0 > /proc/sys/kernel/panic
                echo c > /proc/sysrq-trigger
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-panic", running: probe, network: nil)
            defer { remove(files) }
            defer { environment.stop(spec) }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("PANICPROBE-READY")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            try #require(
                try await environment.eventually(timeout: .seconds(30), every: .milliseconds(100)) {
                    environment.console(of: spec).contains("Kernel panic - not syncing: ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let panicked = ContinuousClock.now
            let failed = try await environment.eventually(timeout: .seconds(10), every: .milliseconds(100)) {
                try environment.status(of: spec)?.state == .failed
            }
            print(
                "The engine's machine was failed \(ContinuousClock.now - panicked) after its console showed the panic")
            #expect(failed, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let detail = try environment.status(of: spec)?.detail ?? ""
            // The detail says where the kernel's words are; the event holds them (ADR-0102).
            #expect(detail.contains("its event and the console log hold the kernel's message"), "\(detail)")
            #expect(!detail.contains("sysrq"), "\(detail)")
            #expect(
                try environment.events(of: spec).contains {
                    $0.contains("the guest's kernel panicked") && $0.contains("sysrq triggered crash")
                })
        }

        // Timing-sensitive: the console no longer writes on a vCPU thread, so a host disk under load does not make the
        // guest's console hold its CPU (ADR-0073). Each boot is a new copy of the image, under HostDiskLoad. The first
        // boot's command line is the image's, so the probe sends the kernel's whole log through the UART instead.
        @Test(.timeLimit(.minutes(60)), arguments: ["debian-13", "ubuntu-26.04"])
        func bootsLinuxWhileTheHostDiskIsBusy(image: String) async throws {
            let environment = try #require(environment)
            let probe = """
                dmesg -n 8
                dmesg > /dev/ttyAMA0
                systemctl is-system-running --wait > /dev/null 2>&1
                echo BUSYPROBE-BOOTED > /dev/ttyAMA0
                """
            for boot in 1...3 {
                try await HostDiskLoad.during(in: environment.workDirectory) {
                    let started = ContinuousClock.now
                    // Without a network systemd-networkd-wait-online holds cloud-init, and the probe, for 120 s.
                    let (spec, files) = try await environment.startEngineLinux(
                        named: "uefi-busy-\(boot)", image: image, running: probe,
                        network: .nat(macAddress: .randomLocallyAdministered()))
                    defer { remove(files) }
                    defer { environment.stop(spec) }
                    // Ubuntu reaches multi-user.target once snapd has seeded, which the host's flushes slow past 2
                    // minutes: the bound only catches a boot that hangs.
                    #expect(
                        try await environment.eventually(timeout: .seconds(300)) {
                            environment.console(of: spec).contains("BUSYPROBE-BOOTED")
                        }, "boot \(boot) of \(image) took over 300 s")
                    let console = Self.text(of: environment.console(of: spec))
                    // Ubuntu's preemptible RCU prints rcu_preempt where Debian's prints rcu_sched.
                    for stall in [
                        "soft lockup", "hard LOCKUP", "detected stalls on CPUs/tasks", "self-detected stall on CPU",
                    ] {
                        #expect(!console.contains(stall), "boot \(boot) of \(image): \(console.suffix(3000))")
                    }
                    print("\(image) boot \(boot) under host disk load: \(ContinuousClock.now - started)")
                }
            }
        }

        // A data disk that still shares its data with a host file gets its own before the guest runs, so that no guest
        // write waits for APFS; the host file keeps its stream (ADR-0053).
        @Test(.timeLimit(.minutes(10)))
        func separatesASharedDiskBeforeTheGuestRuns() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let host = environment.workDirectory.appending(path: "shared-\(unique).img")
            let data = environment.workDirectory.appending(path: "shared-\(unique)-data.img")
            defer { remove([host, data]) }
            FileManager.default.createFile(atPath: host.path, contents: nil)
            try #require(truncate(host.path, 1 << 30) == 0)
            try IntegrationEnvironment.scatter(host, writes: 20_000)
            #expect(copyfile(host.path, data.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0)
            let stream = try IntegrationEnvironment.cloneID(of: host)
            #expect(try IntegrationEnvironment.fullClones(of: data) == 2)

            let (spec, removable) = try await environment.startEngineLinux(
                named: "uefi-shared", running: "echo SHARED-PROBE > /dev/ttyAMA0", network: nil,
                dataDisks: [DiskSpec(image: data)])
            defer { remove(removable) }
            defer { environment.stop(spec) }

            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .running
                })
            #expect(try IntegrationEnvironment.fullClones(of: data) == 1)
            #expect(try IntegrationEnvironment.cloneID(of: host) == stream)
            // Only guest code, the firmware's driver first, creates a controller's I/O queues.
            let queue = "created I/O submission queue"
            var log = ""
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    log = try environment.run(environment.cli, "vm", "logs", spec.name, "--source", "worker")
                    return log.contains(queue)
                }, "\(log.suffix(2000))")
            let lines = log.split(whereSeparator: \.isNewline)
            let split = try #require(
                lines.firstIndex {
                    $0.contains("\(data.lastPathComponent) shared its data with a clone; splitting it took")
                },
                "\(log.suffix(2000))")
            let guestRan = try #require(lines.firstIndex { $0.contains(queue) })
            #expect(split < guestRan, "\(lines[split]) came after \(lines[guestRan])")
        }

        // The guest sleeps after each marker, so that the host reads the image between steps (ADR-0075).
        @Test(.timeLimit(.minutes(10)))
        func returnsTrimmedBlocksToTheMac() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let data = environment.workDirectory.appending(path: "trim-\(unique)-data.img")
            FileManager.default.createFile(atPath: data.path, contents: nil)
            try #require(truncate(data.path, 2 << 30) == 0)
            defer { remove([data]) }
            let volume = try ImageVolume.attach(
                size: "64m", named: "OSMTRIM", at: environment.workDirectory.appending(path: "trim-\(unique).dmg"),
                fileSystem: "ExFAT")
            defer { volume.eject() }
            let exfat = try volume.fill("disk.img", bytes: 32 << 20)
            let probe = """
                systemctl stop fstrim.timer fstrim.service
                for controller in /sys/class/nvme/nvme*; do
                  case "$(tr -d ' ' < $controller/serial)" in
                    OSMATES2) data=/dev/$(basename $controller)n1 ;;
                    OSMATES3) exfat=/dev/$(basename $controller)n1 ;;
                  esac
                done
                {
                echo TRIMPROBE-BEGIN
                for disk in $data $exfat; do
                  queue=/sys/block/${disk#/dev/}/queue
                  echo QUEUE ${disk#/dev/} $(cat $queue/discard_granularity $queue/discard_max_hw_bytes \\
                    $queue/write_zeroes_max_bytes)
                done
                head -c 256M /dev/urandom | dd of=$data bs=1M seek=1536 iflag=fullblock oflag=direct conv=fsync \\
                  status=none
                echo PATTERN; sleep 20
                blkdiscard -z -o $((1536 << 20)) -l $((128 << 20)) $data
                fallocate --punch-hole -o $((1664 << 20)) -l $((128 << 20)) $data
                cmp -n $((256 << 20)) -i $((1536 << 20)):0 $data /dev/zero && echo ZEROES-READ
                echo ZEROED; sleep 20
                mkfs.ext4 -q $data
                mount -o nodiscard $data /mnt
                head -c 64M /dev/urandom > /mnt/kept
                sha256sum /mnt/kept > /root/kept.sha256
                head -c 1G /dev/urandom > /mnt/deleted
                sync
                echo WRITTEN; sleep 20
                rm /mnt/deleted
                sync
                echo DELETED; sleep 20
                fstrim -v /mnt
                echo TRIMMED; sleep 20
                echo 3 > /proc/sys/vm/drop_caches
                sha256sum -c /root/kept.sha256 > /dev/null && echo CHECKSUM-KEPT
                blkdiscard $exfat
                head -c 1M /dev/urandom | dd of=$exfat bs=1M seek=4 iflag=fullblock oflag=direct conv=fsync status=none
                fallocate --punch-hole -o $((4 << 20)) -l $((1 << 20)) $exfat
                cmp -n $((1 << 20)) -i $((4 << 20)):0 $exfat /dev/zero && echo EXFAT-ZEROES-READ
                echo DONE
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                """
            let (spec, removable) = try await environment.startEngineLinux(
                named: "uefi-trim", running: probe, network: nil,
                dataDisks: [DiskSpec(image: data), DiskSpec(image: exfat)])
            defer { remove(removable) }
            defer { environment.stop(spec) }
            func console() -> String { Self.text(of: environment.console(of: spec)) }
            // What the data disk takes once the guest shows `marker`.
            func allocated(at marker: String, timeout: Duration = .seconds(120)) async throws -> UInt64 {
                let shown = try await environment.eventually(timeout: timeout) { console().contains("\(marker)\n") }
                try #require(shown, "no \(marker): \(console().suffix(3000))")
                return try IntegrationEnvironment.allocatedBytes(of: data)
            }
            let mebibyte: UInt64 = 1 << 20

            let pattern = try await allocated(at: "PATTERN", timeout: .seconds(300))
            let zeroed = try await allocated(at: "ZEROED")
            #expect(try Self.file(data, holds: "\0", at: 1536 << 20, count: 256 << 20), "the image reads zeros")
            let written = try await allocated(at: "WRITTEN")
            let deleted = try await allocated(at: "DELETED")
            let trimmed = try await allocated(at: "TRIMMED")
            #expect(
                try await environment.eventually(timeout: .seconds(120)) { console().contains("DONE") },
                "\(console().suffix(3000))")
            let report = console().split(separator: "TRIMPROBE-BEGIN").last.map(String.init) ?? ""
            Attachment.record(report, named: "\(spec.name)-console.txt")
            print(
                "The data disk took \(pattern / mebibyte) MiB with the pattern, \(zeroed / mebibyte) zeroed, "
                    + "\(written / mebibyte) written, \(deleted / mebibyte) deleted, \(trimmed / mebibyte) trimmed.")

            let queues = report.matches(of: /QUEUE (\S+) (\d+) (\d+) (\d+)/).map { ($0.2, $0.3, $0.4) }
            try #require(queues.count == 2, "\(report)")
            #expect(queues[0].0 == "512" && queues[0].1 != "0" && queues[0].2 == "131072", "\(queues[0])")
            #expect(queues[1].1 == "0" && queues[1].2 == "131072", "the ExFAT disk offers no discard: \(queues[1])")
            try #require(pattern >= 256 * mebibyte)
            #expect(zeroed >= pattern - 140 * mebibyte && zeroed <= pattern - 116 * mebibyte, "DEAC's half freed")
            #expect(report.contains("ZEROES-READ\n"), "\(report)")
            #expect(deleted + 64 * mebibyte >= written && deleted <= written + 64 * mebibyte, "nothing trimmed yet")
            #expect(
                trimmed + 900 * mebibyte <= written, "fstrim freed \((written - min(written, trimmed)) / mebibyte) MiB")
            let fstrim = report.firstMatch(of: /\/mnt: .* \((\d+) bytes\) trimmed/).flatMap { UInt64($0.1) }
            #expect((fstrim ?? 0) >= 1 << 30, "\(report)")
            #expect(report.contains("CHECKSUM-KEPT\n"), "\(report)")
            #expect(report.contains("Operation not supported"), "blkdiscard on ExFAT: \(report)")
            #expect(report.contains("EXFAT-ZEROES-READ\n"), "\(report)")
            #expect(try Self.file(exfat, holds: "\0", at: 4 << 20, count: 1 << 20))
            #expect(try !environment.events(of: spec.id.description).contains { $0.contains("failed") })
            let log = try environment.run(environment.cli, "vm", "logs", spec.name, "--source", "worker")
            #expect(
                log.contains("The file system of \(exfat.path) cannot punch holes; the guest's TRIM frees no space"),
                "\(log.suffix(2000))")
        }

        // Whether `count` bytes from `offset` repeat `pattern`, from its start.
        private static func file(_ url: URL, holds pattern: String, at offset: Int, count: Int) throws -> Bool {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            let unit = Array(pattern.utf8)
            var position = 0
            while position < count {
                guard let chunk = try handle.read(upToCount: min(1 << 20, count - position)), !chunk.isEmpty else {
                    return false
                }
                for (index, byte) in chunk.enumerated() where byte != unit[(position + index) % unit.count] {
                    return false
                }
                position += chunk.count
            }
            return true
        }

        // ADR-0054: the engine's keyboard declares usages up to 0xFF, so Ubuntu reads the ISO and JIS keys. A reader of
        // the keyboard's evdev node writes each press and release to the serial console, and KEYPROBE-DROPPED when
        // evdev dropped events for it; at the keyboard's pace it keeps up with a long line (ADR-0066), and a killed
        // MCP session's held key goes up (ADR-0074). agetty hangs up the serial port when it starts, so each line opens
        // it again.
        @Test(.timeLimit(.minutes(15)))
        func reportsISOAndJISKeysToUbuntu() async throws {
            let environment = try #require(environment)
            let probe = """
                python3 - <<'PYTHON'
                import glob, os, struct
                def say(*words):
                    with open('/dev/ttyAMA0', 'w') as console:
                        print(*words, file=console, flush=True)
                names = glob.glob('/sys/class/input/event*/device/name')
                node = next(path.split('/')[4] for path in names if 'USB Keyboard' in open(path).read())
                events = os.open('/dev/input/' + node, os.O_RDONLY)
                say('KEYPROBE-READY')
                while True:
                    _, _, kind, code, value = struct.unpack('qqHHi', os.read(events, 24))
                    if kind == 1 and value in (0, 1):
                        say('KEYPROBE', code, value)
                    elif kind == 0 and code == 3:
                        say('KEYPROBE-DROPPED')
                PYTHON
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-keys", display: DisplaySpec(width: 1280, height: 800), running: probe, network: nil)
            defer { remove(files) }
            defer { environment.stop(spec) }
            // agetty's output can land on the same line ahead of a probe's.
            func probed() -> [String] {
                Self.text(of: environment.console(of: spec)).split(separator: "\n").compactMap { line in
                    line.range(of: "KEYPROBE ").map { line[$0.lowerBound...].trimmingCharacters(in: .whitespaces) }
                }
            }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    Self.text(of: environment.console(of: spec)).contains("KEYPROBE-READY")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")

            let keys = [
                "intl-backslash", "intl-ro", "kana-mode", "intl-yen", "convert", "non-convert", "keypad-comma", "lang1",
                "lang2", "keypad-equal", "f24",
            ]
            try IntegrationEnvironment.run(environment.cli, ["vm", "key", spec.name] + keys)

            // KEY_102ND, KEY_RO, KEY_KATAKANAHIRAGANA, KEY_YEN, KEY_HENKAN, KEY_MUHENKAN, KEY_KPCOMMA, KEY_HANGEUL,
            // KEY_HANJA, KEY_KPEQUAL and KEY_F24 of Linux's input-event-codes.h, each down then up.
            let expected = [86, 89, 93, 124, 92, 94, 121, 122, 123, 117, 194].flatMap {
                ["KEYPROBE \($0) 1", "KEYPROBE \($0) 0"]
            }
            #expect(try await environment.eventually(timeout: .seconds(10)) { probed().count >= expected.count })
            #expect(probed() == expected)

            // DisplayControl's sentence ten times, 950 characters in one request.
            let line = String(
                repeating:
                    "The quick brown fox jumps over the lazy dog, 0123456789 times! THE QUICK BROWN FOX jumps again.",
                count: 10)
            let started = ContinuousClock.now
            try IntegrationEnvironment.run(environment.cli, ["vm", "type", spec.name, line])
            print("Ubuntu on the engine took \(line.count) characters in \(ContinuousClock.now - started).")
            let typed = try USKeyboardLayout.runs(typing: line).flatMap { run in
                let modifiers = run.modifiers
                return modifiers.map { "KEYPROBE \(Self.linuxCode($0)) 1" }
                    + run.keys.flatMap { ["KEYPROBE \(Self.linuxCode($0)) 1", "KEYPROBE \(Self.linuxCode($0)) 0"] }
                    + modifiers.reversed().map { "KEYPROBE \(Self.linuxCode($0)) 0" }
            }
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    probed().count >= expected.count + typed.count
                })
            #expect(Array(probed().dropFirst(expected.count)) == typed)
            #expect(!Self.text(of: environment.console(of: spec)).contains("KEYPROBE-DROPPED"))

            // ADR-0074: an MCP session killed while hold_key holds right Control, KEY_RIGHTCTRL, lets it go.
            let before = probed().count
            let session = try MCPSession(environment: environment, machine: spec.name)
            try session.send(
                "input_actions",
                ["vm": spec.name, "actions": [["action": "hold_key", "text": "right-control", "duration": 30]]])
            #expect(try await environment.eventually(timeout: .seconds(10)) { probed().count > before })
            session.kill()
            let killed = ContinuousClock.now
            while probed().count < before + 2, ContinuousClock.now - killed < .seconds(2) {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(Array(probed().dropFirst(before)) == ["KEYPROBE 97 1", "KEYPROBE 97 0"])
        }

        // The keys of DisplayControl's sentence in Linux's input-event-codes.h.
        static func linuxCode(_ key: Key) -> Int {
            let codes: [Key: Int] = [
                .q: 16, .w: 17, .e: 18, .r: 19, .t: 20, .y: 21, .u: 22, .i: 23, .o: 24, .p: 25, .a: 30, .s: 31, .d: 32,
                .f: 33, .g: 34, .h: 35, .j: 36, .k: 37, .l: 38, .z: 44, .x: 45, .c: 46, .v: 47, .b: 48, .n: 49, .m: 50,
                .digit1: 2, .digit2: 3, .digit3: 4, .digit4: 5, .digit5: 6, .digit6: 7, .digit7: 8, .digit8: 9,
                .digit9: 10, .digit0: 11, .space: 57, .comma: 51, .period: 52, .shift: 42,
            ]
            return codes[key] ?? -1
        }

        // ADR-0059: Ubuntu autosuspends the keyboard and the tablet once allowed, which it refuses for a device that
        // cannot wake, and gets every key and move after each suspend through the device's remote wakeup. A reader of
        // both evdev nodes writes the devices' power state and their events to the serial console; agetty hangs up the
        // serial port when it starts, so each line opens it again. usbcore's debug lines say why Linux refused.
        @Test(.timeLimit(.minutes(15)))
        func wakesTheSuspendedKeyboardAndTablet() async throws {
            let environment = try #require(environment)
            let probe = """
                python3 - <<'PYTHON'
                import glob, os, select, struct, subprocess, time
                def say(*words):
                    with open('/dev/ttyAMA0', 'w') as console:
                        print('WAKEPROBE', *words, file=console, flush=True)
                def read(path):
                    try:
                        return open(path).read().strip()
                    except OSError:
                        return 'missing'
                usb = {}
                for path in glob.glob('/sys/bus/usb/devices/*'):
                    if read(path + '/idVendor') == '1209' and read(path + '/idProduct') in ('0001', '0002'):
                        usb[read(path + '/idProduct')] = path
                for product, path in sorted(usb.items()):
                    say('WAKEUP', product, read(path + '/power/wakeup'))
                for led in sorted(glob.glob('/sys/class/leds/input*::*lock/brightness')):
                    say('LED', led.split('/')[4], read(led))
                nodes = []
                for name in glob.glob('/sys/class/input/event*/device/name'):
                    if 'OSMates USB Keyboard' in read(name) or 'OSMates USB Tablet' in read(name):
                        nodes.append(os.open('/dev/input/' + name.split('/')[4], os.O_RDONLY | os.O_NONBLOCK))
                try:
                    open('/sys/kernel/debug/dynamic_debug/control', 'w').write('module usbcore +p')
                except OSError as error:
                    say('DEBUG', error)
                for path in usb.values():
                    open(path + '/power/autosuspend_delay_ms', 'w').write('1000')
                    open(path + '/power/control', 'w').write('auto')
                say('READY', len(usb), len(nodes))
                started = time.monotonic()
                last = None
                ever = False
                told = False
                while True:
                    for node in select.select(nodes, [], [], 0.05)[0]:
                        data = os.read(node, 24 * 64)
                        for offset in range(0, len(data), 24):
                            _, _, kind, code, value = struct.unpack('qqHHi', data[offset:offset + 24])
                            if kind == 1 and value in (0, 1):
                                say('KEY', code, value)
                            elif kind == 3 and code in (0, 1):
                                say('ABS', code, value)
                    states = [read(path + '/power/runtime_status') for path in usb.values()]
                    if states != last:
                        say('STATE', round(time.monotonic() - started, 1), *states)
                        if len(states) == 2 and all(state == 'suspended' for state in states):
                            say('SUSPENDED')
                            ever = True
                        last = states
                    if not ever and not told and time.monotonic() - started > 60:
                        say('NOT-SUSPENDED', *states)
                        for product, path in sorted(usb.items()):
                            say('POWER', product, *[read(path + '/power/' + name) for name in (
                                'control', 'wakeup', 'runtime_status', 'runtime_usage', 'runtime_active_kids')])
                        log = subprocess.run(['dmesg'], capture_output=True, text=True).stdout.splitlines()
                        for line in [line for line in log if 'usb' in line][-40:]:
                            say('DMESG', line)
                        told = True
                PYTHON
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-wake", display: DisplaySpec(width: 1280, height: 800), running: probe, network: nil)
            defer { remove(files) }
            defer { environment.stop(spec) }
            defer { Attachment.record(Self.text(of: environment.console(of: spec)), named: "\(spec.name)-console.txt") }
            // agetty's prompt can land on the same line ahead of a probe's.
            func probed() -> [String] {
                Self.text(of: environment.console(of: spec)).split(separator: "\n").compactMap { line in
                    line.range(of: "WAKEPROBE ").map { line[$0.upperBound...].trimmingCharacters(in: .whitespaces) }
                }
            }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    probed().contains { $0.hasPrefix("READY") }
                },
                "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let started = Date.now
            print(probed().filter { $0.hasPrefix("WAKEUP") || $0.hasPrefix("LED") || $0.hasPrefix("READY") })

            func linkLines() -> [Substring] {
                ((try? environment.workerLog(of: spec.name, since: started)) ?? []).filter { $0.contains("xHCI") }
            }

            // Each cycle waits for both devices to suspend after the last input, then sends input and expects exactly
            // its events.
            var cycles = 0
            var suspensions = 0
            func afterBothSuspend(_ send: () throws -> Void, expect events: [String]) async throws {
                let suspended = try await environment.eventually(timeout: .seconds(90)) {
                    probed().filter { $0 == "SUSPENDED" }.count > suspensions
                        || probed().contains { $0.hasPrefix("NOT-SUSPENDED") }
                }
                try #require(
                    suspended && !probed().contains { $0.hasPrefix("NOT-SUSPENDED") },
                    "Ubuntu did not suspend both devices: \(probed().suffix(60)); the worker: \(linkLines())")
                cycles += 1
                suspensions = probed().filter { $0 == "SUSPENDED" }.count
                let before = probed().filter { $0.hasPrefix("KEY") || $0.hasPrefix("ABS") }.count
                let sent = ContinuousClock.now
                try send()
                func seen() -> [String] {
                    Array(probed().filter { $0.hasPrefix("KEY") || $0.hasPrefix("ABS") }.dropFirst(before))
                }
                _ = try await environment.eventually(timeout: .seconds(10)) { seen().count >= events.count }
                print("Cycle \(cycles): \(seen().count) events in \(ContinuousClock.now - sent).")
                #expect(seen() == events, "cycle \(cycles)")
            }

            // KEY_A, KEY_B and KEY_C, each down and up.
            try await afterBothSuspend(
                { try environment.run(environment.cli, "vm", "key", spec.name, "a", "b", "c") },
                expect: [30, 48, 46].flatMap { ["KEY \($0) 1", "KEY \($0) 0"] })
            // The tablet's X and Y run from 0 to 32767, at the centre of the pixel of the display Ubuntu shows, which its
            // console leaves at the firmware's mode.
            let shot = environment.workDirectory.appending(path: "\(spec.name).png")
            try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", shot.path)
            defer { try? FileManager.default.removeItem(at: shot) }
            let image = try #require(
                CGImageSourceCreateWithURL(shot as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            let (x, y) = (image.width * 3 / 4, image.height * 2 / 3)
            let scaled = [(x, image.width), (y, image.height)].map {
                Int(((Double($0.0) + 0.5) / Double($0.1) * 32767).rounded())
            }
            try await afterBothSuspend(
                { try environment.run(environment.cli, "vm", "move", spec.name, "\(x)", "\(y)") },
                expect: ["ABS 0 \(scaled[0])", "ABS 1 \(scaled[1])"])
            // KEY_LEFTSHIFT held around KEY_D.
            try await afterBothSuspend(
                { try environment.run(environment.cli, "vm", "key", spec.name, "shift+d") },
                expect: ["KEY 42 1", "KEY 32 1", "KEY 32 0", "KEY 42 0"])

            let lines = try environment.workerLog(of: spec.name, since: started)
            Attachment.record(lines.joined(separator: "\n"), named: "\(spec.name)-worker.txt")
            for port in [1, 2] {
                #expect(lines.contains { $0.contains("xHCI port \(port) suspended, remote wakeup on") }, "port \(port)")
                #expect(lines.contains { $0.contains("xHCI port \(port) resumed by its device") }, "port \(port)")
            }
        }

        // ADR-0178: a key wakes Ubuntu from suspend to idle within 2 seconds, and a click once the tablet may wake.
        // The console stays on through suspend and the PM core logs its steps, so a resume that hangs shows what it
        // last printed; OSMATES_ENGINE_SLEEP_DEBUG=1 also puts each device's suspend and resume call and the kernel's
        // debug lines, the PM core's steps among them, on the console, which slows each cycle.
        @Test(.timeLimit(.minutes(15)))
        func wakesFromSuspendToIdleByKey() async throws {
            let environment = try #require(environment)
            let loglevel = IntegrationEnvironment.setting("OSMATES_ENGINE_SLEEP_DEBUG") == "1" ? "8" : ""
            let probe = """
                systemctl is-system-running --wait > /dev/null 2>&1
                python3 - <<'PYTHON'
                import glob, os, subprocess, time
                def say(*words):
                    with open('/dev/ttyAMA0', 'w') as console:
                        print('SLEEPPROBE', *words, file=console, flush=True)
                def read(path):
                    try:
                        return open(path).read().strip()
                    except OSError:
                        return 'missing'
                def write(path, value):
                    try:
                        open(path, 'w').write(value)
                        say('SET', path, value)
                    except OSError as error:
                        say('NOTSET', path, error)
                # no_console_suspend, and the PM core's own messages; with the debug setting, every device's suspend
                # and resume call and the debug lines on the console too.
                write('/sys/module/printk/parameters/console_suspend', 'N')
                write('/sys/power/pm_debug_messages', '1')
                if '\(loglevel)':
                    write('/sys/power/pm_print_times', '1')
                    subprocess.run(['dmesg', '-n', '\(loglevel)'])
                def count(name):
                    value = read('/sys/power/suspend_stats/' + name)
                    return int(value) if value.isdigit() else 0
                controllers = [path for path in glob.glob('/sys/bus/pci/devices/*') if read(path + '/class') == '0x0c0330']
                say('CONTROLLER', *[os.path.basename(path) + '=' + read(path + '/power/wakeup') for path in controllers])
                say('SLEEP', read('/sys/power/mem_sleep'))
                say('PME', len(glob.glob('/sys/bus/pci_express/drivers/pcie_pme/*:pcie*')))
                tablets = [path for path in glob.glob('/sys/bus/usb/devices/*')
                           if read(path + '/idVendor') == '1209' and read(path + '/idProduct') == '0002']
                for cycle in range(1, 7):
                    if cycle == 6:
                        for path in tablets:
                            open(path + '/power/wakeup', 'w').write('enabled')
                    success, failed = count('success'), count('fail')
                    say('SUSPENDING', cycle)
                    result = subprocess.run(['systemctl', 'suspend'], capture_output=True, text=True)
                    if result.returncode != 0:
                        say('REFUSED', cycle, result.stderr.strip())
                        break
                    while count('success') == success and count('fail') == failed:
                        time.sleep(0.02)
                    say('RESUMED' if count('success') > success else 'FAILED', cycle)
                    time.sleep(5)
                say('DONE')
                PYTHON
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-sleep", display: DisplaySpec(width: 1280, height: 800), running: probe, network: nil)
            defer { remove(files) }
            defer { environment.stop(spec) }
            defer { Attachment.record(Self.text(of: environment.console(of: spec)), named: "\(spec.name)-console.txt") }
            func probed() -> [String] {
                Self.text(of: environment.console(of: spec)).split(separator: "\n").compactMap { line in
                    line.range(of: "SLEEPPROBE ").map { line[$0.upperBound...].trimmingCharacters(in: .whitespaces) }
                }
            }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    probed().contains { $0.hasPrefix("SUSPENDING 1") }
                },
                "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let started = Date.now
            #expect(probed().contains("CONTROLLER 0000:01:00.0=enabled"), "\(probed())")
            #expect(probed().contains { $0.hasPrefix("SLEEP") && $0.contains("[s2idle]") }, "\(probed())")
            #expect(
                probed().contains { $0.hasPrefix("PME ") && $0 != "PME 0" },
                "no PME service on the root port: \(probed())")

            for cycle in 1...6 {
                let suspending = try await environment.eventually(timeout: .seconds(120)) {
                    probed().contains("SUSPENDING \(cycle)") || probed().contains { $0.hasPrefix("REFUSED") }
                }
                try #require(suspending && !probed().contains { $0.hasPrefix("REFUSED") }, "\(probed().suffix(10))")
                // Linux freezes its tasks and suspends its devices in a second or two; it must not wake by itself.
                try await Task.sleep(for: .seconds(10))
                try #require(!probed().contains("RESUMED \(cycle)"), "cycle \(cycle) woke before the input")
                let input = cycle == 6 ? ["vm", "click", spec.name, "640", "400"] : ["vm", "key", spec.name, "a"]
                let cli = environment.cli
                let sent = ContinuousClock.now
                let sending = Task.detached { try IntegrationEnvironment.finished(cli, input) }
                let woke = try await environment.eventually(timeout: .seconds(30)) {
                    probed().contains("RESUMED \(cycle)") || probed().contains("FAILED \(cycle)")
                }
                let took = ContinuousClock.now - sent
                _ = try? await sending.value
                if !woke {
                    // Two samples a minute apart tell a guest spinning in its resume from a worker stuck on a lock.
                    let pid = try? environment.status(of: spec)?.workerProcessIdentifier
                    func keepTheWorker(as label: String) {
                        let tail = Self.text(of: environment.console(of: spec)).split(separator: "\n").suffix(40)
                        print(
                            "Cycle \(cycle) did not wake, \(label); worker \(pid.map { "\($0)" } ?? "unknown"), the "
                                + "console's last lines:\n\(tail.joined(separator: "\n"))")
                        if let pid {
                            environment.keepASample(ofWorker: pid, as: "\(spec.name)-cycle-\(cycle)-\(label)")
                        }
                    }
                    keepTheWorker(as: "at-30-s")
                    try await Task.sleep(for: .seconds(60))
                    keepTheWorker(as: "at-90-s")
                    environment.keepTheScreen(of: spec.name, as: "cycle-\(cycle)-after-60-s")
                    Attachment.record(
                        Self.text(of: environment.console(of: spec)),
                        named: "\(spec.name)-console-cycle-\(cycle)-60-s.txt")
                    let worker = (try? environment.workerLog(of: spec.name, since: started)) ?? ["vm logs did not run"]
                    Attachment.record(worker.joined(separator: "\n"), named: "\(spec.name)-worker-cycle-\(cycle).txt")
                }
                print("Cycle \(cycle): resumed \(took) after the input.")
                #expect(woke && probed().contains("RESUMED \(cycle)"), "cycle \(cycle): \(probed().suffix(6))")
                #expect(took < .seconds(2), "cycle \(cycle) took \(took)")
            }
            let lines = try environment.workerLog(of: spec.name, since: started)
            Attachment.record(lines.joined(separator: "\n"), named: "\(spec.name)-worker.txt")
            #expect(lines.contains { $0.contains("xHCI port 1 woke the guest with a PME") }, "\(lines.suffix(40))")
        }

        // The vCPU threads run at user-initiated QoS, which a worker launched as osmatesd launches it has at priority 37,
        // ahead of the Mac's default-QoS work at 31 (ADR-0070). Ubuntu spins on its 4 CPUs.
        @Test(.timeLimit(.minutes(10)))
        func runsItsVCPUsAtUserInitiatedQoS() async throws {
            let environment = try #require(environment)
            let probe = """
                systemctl is-system-running --wait > /dev/null 2>&1
                echo QOSPROBE-BUSY > /dev/ttyAMA0
                for cpu in 0 1 2 3; do
                  taskset -c $cpu timeout 60 sh -c 'while :; do :; done' &
                done
                wait
                echo QOSPROBE-DONE > /dev/ttyAMA0
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-qos", running: probe, network: nil, cpuCount: 4)
            defer { remove(files) }
            defer { environment.stop(spec) }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("QOSPROBE-BUSY")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let worker = try #require(try environment.status(of: spec)?.workerProcessIdentifier)
            // ps's CPU share follows a thread over seconds.
            try await Task.sleep(for: .seconds(15))
            let threads = try Self.threads(of: worker, in: environment)
            try #require(!threads.isEmpty, "ps -M listed no thread of the worker")
            #expect(
                !environment.console(of: spec).contains("QOSPROBE-DONE"), "the guest stopped spinning before ps read")
            Attachment.record(
                threads.map { "\($0.priority) \($0.cpu)" }.joined(separator: "\n"), named: "\(spec.name)-threads.txt")
            let busy = threads.filter { $0.cpu >= 50 }
            print("The worker's busy threads ran at priorities \(busy.map(\.priority)).")
            #expect(busy.filter { $0.priority == 37 }.count >= 4, "\(threads)")
        }

        // ADR-0018: Debian 13 with 4 vCPUs takes the redistributor region the MADT gives, which is more than its vCPUs'
        // frames, brings every vCPU online through its redistributor, and every device still claims its registers.
        @Test(.timeLimit(.minutes(10)))
        func bringsEveryVCPUOnlineThroughTheRedistributors() async throws {
            let environment = try #require(environment)
            let probe = """
                systemctl mask --runtime --now serial-getty@ttyAMA0.service
                {
                echo GICPROBE-BEGIN
                echo nproc $(nproc)
                echo online $(cat /sys/devices/system/cpu/online)
                echo columns $(head -1 /proc/interrupts)
                echo gicv3 $(grep -c GICv3 /proc/interrupts)
                grep GICR /proc/iomem | sed 's/^ */iomem /'
                grep '^ *09000000-09000fff : ' /proc/iomem | sed 's/^ */uart /'
                dmesg | grep -e 'overlapping address' -e 'failed to claim resource' -e "can't request region" \\
                  -e 'amba_device_add() failed' | sed 's/^/conflict /'
                echo GICPROBE-END
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-gic", image: "debian-13", running: probe, network: nil, cpuCount: 4)
            defer { remove(files) }
            defer { environment.stop(spec) }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("GICPROBE-END")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let console = Self.text(of: environment.console(of: spec))
            Attachment.record(console, named: "\(spec.name)-console.txt")
            let report = (console.split(separator: "GICPROBE-BEGIN").last ?? "").split(separator: "\n").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            #expect(report.contains("nproc 4") && report.contains("online 0-3"), "\(report)")
            #expect(report.contains("columns CPU0 CPU1 CPU2 CPU3"), "\(report)")
            #expect(report.contains { $0.hasPrefix("gicv3 ") && $0 != "gicv3 0" }, "\(report)")
            let region = try #require(
                report.first(where: { $0.hasPrefix("iomem ") && $0.hasSuffix(" : GICR") }), "\(report)")
            let bounds = region.dropFirst("iomem ".count).prefix { $0 != " " }.split(separator: "-").compactMap {
                UInt64($0, radix: 16)
            }
            try #require(bounds.count == 2, "\(region)")
            // MemoryMap.gicRedistributors, past the 4 vCPUs' 128 KiB frames, and below the TPM at 0x0C00_0000.
            #expect(bounds[0] == 0x0A00_0000 && bounds[1] > 0x0A07_FFFF && bounds[1] < 0x0C00_0000, "\(region)")
            #expect(report.contains { $0.hasPrefix("uart 09000000-09000fff : ") }, "\(report)")
            #expect(!report.contains { $0.hasPrefix("conflict ") }, "\(report)")
        }

        // Ubuntu with 4 vCPUs finds, from the PPTT, one package and one cluster of 4 cores, each with its level 1 data and
        // instruction caches, and one level 2 they share, of the sizes Hypervisor.framework's vCPU configuration gives;
        // and the DBG2, but no IORT (ADR-0076).
        @Test(.timeLimit(.minutes(10)))
        func describesItsProcessorsAndCaches() async throws {
            let environment = try #require(environment)
            let caches = try VCPUCaches.current()
            let probe = """
                systemctl is-system-running --wait > /dev/null 2>&1
                {
                for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
                  topology=$cpu/topology
                  echo "OSMATES-CPU ${cpu##*cpu} $(cat $topology/physical_package_id) $(cat $topology/cluster_id)" \
                    "$(cat $topology/core_id) $(cat $topology/thread_siblings_list)"
                  for index in $cpu/cache/index*; do
                    echo "OSMATES-CACHE ${cpu##*cpu} ${index##*index} $(cat $index/level) $(cat $index/type)" \
                      "$(cat $index/size) $(cat $index/ways_of_associativity) $(cat $index/coherency_line_size)" \
                      "$(cat $index/shared_cpu_list)"
                  done
                done
                echo "OSMATES-TABLES $(ls /sys/firmware/acpi/tables | tr '\\n' ' ')"
                echo OSMATES-PROCESSORS-DONE
                } > /dev/ttyAMA0
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-processors", running: probe, network: nil, cpuCount: 4)
            defer { remove(files) }
            defer { environment.stop(spec) }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("OSMATES-PROCESSORS-DONE")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let console = Self.text(of: environment.console(of: spec))
            Attachment.record(console, named: "\(spec.name)-console.txt")

            let cpus = console.matches(of: /OSMATES-CPU (\d+) (\d+) (\d+) (\d+) (\S+)/).map {
                (
                    cpu: String($0.output.1), package: String($0.output.2), cluster: String($0.output.3),
                    core: String($0.output.4), siblings: String($0.output.5)
                )
            }
            #expect(cpus.map(\.cpu).sorted() == ["0", "1", "2", "3"], "\(cpus)")
            #expect(Set(cpus.map(\.package)).count == 1 && Set(cpus.map(\.cluster)).count == 1, "\(cpus)")
            #expect(cpus.map(\.core).sorted() == ["0", "1", "2", "3"], "\(cpus)")
            #expect(cpus.allSatisfy { $0.siblings == $0.cpu }, "\(cpus)")

            let listed = Set(
                console.matches(of: /OSMATES-CACHE (\d+ \d+ \d+ \w+ \S+ \d+ \d+ \S+)/).map { String($0.output.1) })
            // CPU, index, level, type, size, ways, line size and the CPUs that share it, as sysfs gives them.
            func line(_ cpu: Int, _ index: Int, _ type: String, _ cache: VCPUCaches.Cache, _ shared: String) -> String {
                let level = type == "Unified" ? 2 : 1
                return "\(cpu) \(index) \(level) \(type) \(cache.kibibytes)K \(cache.ways) \(cache.lineSize) \(shared)"
            }
            let expected = Set(
                (0..<4).flatMap { cpu in
                    [
                        line(cpu, 0, "Data", caches.l1Data, "\(cpu)"),
                        line(cpu, 1, "Instruction", caches.l1Instruction, "\(cpu)"),
                        line(cpu, 2, "Unified", caches.l2, "0-3"),
                    ]
                })
            #expect(listed == expected, "\(caches)")

            let tables = try #require(console.firstMatch(of: /OSMATES-TABLES ([^\n]*)/)).output.1.split(separator: " ")
            #expect(tables.contains("PPTT") && tables.contains("DBG2"), "\(tables)")
            #expect(!tables.contains("IORT"), "\(tables)")
        }

        // Every 5 seconds an engine machine tells how busy its guest kept its vCPUs, which Ubuntu's /proc/stat agrees
        // with, and the CPU and power its worker takes on the Mac (ADR-0076). The watts while the guest spins on its 4
        // vCPUs are ADR-0002's canary for ri_energy_nj.
        @Test(.timeLimit(.minutes(10)))
        func reportsWhatTheGuestAndItsProcessDo() async throws {
            let environment = try #require(environment)
            let probe = """
                systemctl is-system-running --wait > /dev/null 2>&1
                mark() { echo "OSMATES-$1 $(head -1 /proc/stat)" > /dev/ttyAMA0; }
                mark IDLE; sleep 15; mark IDLE15; sleep 30; mark IDLE45
                for cpu in 0 1 2 3; do
                  taskset -c $cpu timeout 50 sh -c 'while :; do :; done' &
                done
                mark BUSY; sleep 10; mark BUSY10; sleep 30; mark BUSY40
                wait
                mark DONE
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-activity", running: probe, network: nil, cpuCount: 4)
            defer { remove(files) }
            defer { environment.stop(spec) }

            var marks: [String: (seen: ContinuousClock.Instant, stat: [UInt64])] = [:]
            var readings: [(at: ContinuousClock.Instant, activity: MachineActivity?)] = []
            let deadline = ContinuousClock.now + .seconds(420)
            var lastReading = ContinuousClock.now - .seconds(5)
            while marks["DONE"] == nil, ContinuousClock.now < deadline {
                let now = ContinuousClock.now
                for match in Self.text(of: environment.console(of: spec)).matches(of: /OSMATES-(\w+) cpu +([\d ]+)/)
                where marks[String(match.output.1)] == nil {
                    marks[String(match.output.1)] = (
                        now, match.output.2.split(separator: " ").compactMap { UInt64($0) }
                    )
                }
                if now - lastReading >= .seconds(5) {
                    lastReading = now
                    readings.append((now, try environment.info(of: spec.name).activity))
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            try #require(marks["DONE"] != nil, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")

            // 1 - (idle + iowait) / (user, nice, system, idle, iowait, irq, softirq and steal), between two marks.
            func guestShare(_ from: String, _ to: String) throws -> Double {
                let (first, last) = (try #require(marks[from]?.stat), try #require(marks[to]?.stat))
                try #require(first.count >= 8 && last.count >= 8)
                let delta = (0..<8).map { Double(last[$0] - first[$0]) }
                return 1 - (delta[3] + delta[4]) / delta.reduce(0, +)
            }
            // The readings taken `range` seconds after the mark, whose 5 seconds lie between its two /proc/stat lines.
            func activities(after mark: String, _ range: ClosedRange<Double>) throws -> [MachineActivity] {
                let start = try #require(marks[mark]?.seen)
                return readings.filter { range.contains(($0.at - start) / .seconds(1)) }.compactMap(\.activity)
            }
            func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(max(values.count, 1)) }

            let idle = try activities(after: "IDLE", 25...45)
            let busy = try activities(after: "BUSY", 20...40)
            try #require(idle.count >= 3 && busy.count >= 3, "\(readings)")
            let (idleShare, busyShare) = (try guestShare("IDLE15", "IDLE45"), try guestShare("BUSY10", "BUSY40"))
            let (idleBusy, busyBusy) = (mean(idle.compactMap(\.guestBusy)), mean(busy.compactMap(\.guestBusy)))
            let idleWatts = mean(idle.compactMap(\.watts))
            let busyWatts = mean(busy.compactMap(\.watts))
            let busyCPU = mean(busy.map(\.macCPU))
            print(
                "Idle: guest \(idleBusy) against /proc/stat's \(idleShare), Mac CPU \(mean(idle.map(\.macCPU))), "
                    + "\(idleWatts) W. Busy: guest \(busyBusy) against \(busyShare), Mac CPU \(busyCPU), \(busyWatts) W."
            )
            Attachment.record(
                readings.map { "\($0.at) \(String(describing: $0.activity))" }.joined(separator: "\n"),
                named: "\(spec.name)-activity.txt")
            #expect(idleBusy < 0.3 && abs(idleBusy - idleShare) <= 0.1, "\(idle)")
            #expect(busyBusy > 0.8 && abs(busyBusy - busyShare) <= 0.1, "\(busy)")
            #expect(busyCPU >= 3.0, "\(busy)")
            #expect(
                (idle + busy).allSatisfy { (4_000...7_000).contains($0.elapsed.count) && $0.guestCPUs == 4 },
                "\(readings)")
            // ADR-0002's canary: ri_energy_nj counts the worker's energy, or no watts show.
            #expect(busy.allSatisfy { $0.watts != nil } && busyWatts >= idleWatts + 1, "\(idle) \(busy)")
        }

        // ADR-0097: a page the host and the guest both touch counts once in the worker's footprint, and every
        // page the guest touches counts.
        @Test(.timeLimit(.minutes(15)))
        func countsGuestMemoryOnce() async throws {
            let environment = try #require(environment)
            let work = environment.workDirectory.appending(
                path: "uefi-footprint-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { remove([work]) }
            let data = work.appending(path: "data.img")
            FileManager.default.createFile(atPath: data.path, contents: nil)
            try #require(truncate(data.path, 6 << 30) == 0)
            let (spec, files) = try await environment.startEngineLinux(
                named: "uefi-footprint", running: Self.footprintProbe, network: nil, cpuCount: 4,
                memorySize: 4 << 30, files: work, dataDisks: [DiskSpec(image: data)],
                suspension: work.appending(path: "suspended", directoryHint: .isDirectory))
            defer { remove(files) }
            defer { environment.stop(spec) }
            defer {
                if (try? environment.status(of: spec)?.state) == .suspended {
                    _ = try? environment.run(environment.cli, "vm", "stop", spec.id.description, "--discard")
                }
            }
            func console() -> String { Self.text(of: environment.console(of: spec)) }
            func values(of name: String) -> [UInt64] {
                console().matches(of: #/OSMATES-FOOTPRINT (\w+)(?: (\d+))?\n/#).filter { $0.output.1 == name }
                    .map { $0.output.2.flatMap { UInt64($0) } ?? 0 }
            }
            func gibibytes(_ bytes: UInt64) -> Double { Double(bytes) / Double(1 << 30) }
            func shown(_ bytes: UInt64) -> String { String(format: "%.2f GiB", gibibytes(bytes)) }
            // The guest stands still for 10 s after each line. A reading is recorded as it is taken, for a run that
            // fails later.
            func footprint(
                at name: String, timeout: Duration, where accepts: (UInt64) -> Bool = { _ in true }
            ) async throws -> UInt64 {
                let appeared = try await environment.eventually(timeout: timeout) {
                    values(of: name).contains(where: accepts)
                }
                try #require(appeared, "no \(name): \(console().suffix(3000))")
                let worker = try #require(try environment.status(of: spec)?.workerProcessIdentifier, "the worker")
                let bytes = try HostMemorySqueeze.physicalFootprint(of: worker)
                let reading = "Worker \(worker) at \(name): \(shown(bytes))"
                print(reading)
                Attachment.record(reading, named: "\(spec.name)-footprint-\(worker)-\(name).txt")
                return bytes
            }

            let booted = try await footprint(at: "BOOTED", timeout: .seconds(300))
            let read = try await footprint(at: "READ", timeout: .seconds(300))
            let filled = try await footprint(at: "FILLED", timeout: .seconds(120))
            let written = try #require(values(of: "SIZE").first, "\(console().suffix(3000))")
            let readings =
                "The worker counted \(shown(booted)) at boot, \(shown(read)) after reading 4 GiB, \(shown(filled)) "
                + "after the guest wrote \(shown(written))."
            print(readings)
            Attachment.record(readings, named: "\(spec.name)-footprint.txt")
            #expect(gibibytes(booted) <= 2, "charged up front: \(readings)")
            #expect(gibibytes(filled) - gibibytes(booted) <= 4.2, "counted twice: \(readings)")
            #expect(gibibytes(filled) - gibibytes(booted) >= gibibytes(written) - 1, "not counted: \(readings)")

            // ADR-0149: vm info's read is up to 30 s old, so a later one may agree with proc_pid_rusage's.
            var memory: MachineMemory?
            var compared = "no reading"
            let agrees = try await environment.eventually(timeout: .seconds(75), every: .seconds(5)) {
                guard let read = try environment.info(of: spec.id.description).memory,
                    let worker = try environment.status(of: spec)?.workerProcessIdentifier
                else { return false }
                let bytes = try HostMemorySqueeze.physicalFootprint(of: worker)
                memory = read
                compared =
                    "vm info \(shown(read.footprint)), peak \(shown(read.peak)), budget \(shown(read.budget.bytes)); "
                    + "proc_pid_rusage \(shown(bytes))"
                return max(read.footprint, bytes) - min(read.footprint, bytes) <= 64 << 20
            }
            print("The worker's memory: \(compared)")
            Attachment.record(compared, named: "\(spec.name)-memory.txt")
            #expect(agrees, "\(compared)")
            let shownMemory = try #require(memory, "vm info has no memory")
            #expect(shownMemory.budget.guestMemory == 4 << 30 && shownMemory.budget.engine == .hypervisor)
            #expect(shownMemory.budget.bytes == (4 << 30) + MemoryBudget.engineAllowance, "\(compared)")
            #expect(!shownMemory.isOverBudget && shownMemory.peak >= shownMemory.footprint, "\(compared)")

            let suspended = try environment.run(environment.cli, "vm", "suspend", spec.id.description)
            try #require(try environment.status(of: spec)?.state == .suspended, "\(suspended)")
            let last = try #require(values(of: "FILLED").last)
            var resuming = spec
            resuming.savedState = .suspension
            let specFile = work.appending(path: "spec.json")
            try JSONEncoder().encode(resuming).write(to: specFile)
            let since = Date.now
            try environment.run(environment.cli, "vm", "start", specFile.path)
            // A whole round after the resume.
            let again = try await footprint(at: "FILLED", timeout: .seconds(120)) { $0 >= last + 2 }
            let restored = try environment.workerLog(of: spec.id.description, since: since).lazy
                .compactMap { $0.firstMatch(of: /Restored \S+ from memory saved .+, (\d+) MiB/) }.first
                .flatMap { UInt64($0.1) }.map { $0 << 20 }
            let resumed =
                "After a suspend and a resume that read \(restored.map(shown) ?? "an unknown size"), the new worker "
                + "counted \(shown(again)) once the guest wrote its memory again."
            print(resumed)
            Attachment.record(resumed, named: "\(spec.name)-footprint-resumed.txt")
            let restoredBytes = try #require(restored, "the worker's Restored line")
            #expect(gibibytes(again) - gibibytes(booted) <= 4.2, "counted twice: \(resumed)")
            #expect(gibibytes(again) >= gibibytes(restoredBytes) - 0.25, "not counted: \(resumed)")
        }

        // Reads 4 GiB of its data disk through the page cache, then writes a byte into every 4 KiB page of all its
        // available memory but 128 MiB, again every 10 seconds.
        static let footprintProbe = #"""
            systemctl is-system-running --wait > /dev/null 2>&1
            sync
            echo 3 > /proc/sys/vm/drop_caches
            for controller in /sys/class/nvme/nvme*; do
              [ "$(tr -d ' ' < $controller/serial)" = OSMATES2 ] && data=/dev/$(basename $controller)n1
            done
            mark() { echo "OSMATES-FOOTPRINT $1" > /dev/ttyAMA0; sleep 10; }
            mark BOOTED
            [ -b "$data" ] && dd if=$data of=/dev/null bs=1M count=4096 status=none && mark READ
            exec python3 -u - <<'PROBE'
            import mmap, time

            def say(line):
                with open("/dev/ttyAMA0", "w") as console:
                    console.write(line + "\n")

            meminfo = dict(line.split(":", 1) for line in open("/proc/meminfo"))
            size = (int(meminfo["MemAvailable"].split()[0]) * 1024 - (128 << 20)) // 4096 * 4096
            memory = mmap.mmap(-1, size)
            say(f"OSMATES-FOOTPRINT SIZE {size}")
            count = 0
            while True:
                count += 1
                value = count % 255 + 1
                for offset in range(0, size, 4096):
                    memory[offset] = value
                say(f"OSMATES-FOOTPRINT FILLED {count}")
                time.sleep(10)
            PROBE
            """#

        // Each thread of a process as `ps -M` lists it: its share of a processor in percent, and its priority.
        private static func threads(
            of process: Int32, in environment: IntegrationEnvironment
        ) throws -> [(cpu: Double, priority: Int)] {
            // In the C locale: a decimal comma would not parse.
            try environment.run(URL(filePath: "/usr/bin/env"), "LC_ALL=C", "/bin/ps", "-M", "-p", "\(process)")
                .split(separator: "\n").dropFirst()
                .compactMap { line in
                    guard let match = line.firstMatch(of: #/([0-9]+\.[0-9]+) +\S+ +([0-9]+)[A-Z]* /#),
                        let cpu = Double(match.1), let priority = Int(match.2)
                    else { return nil }
                    return (cpu, priority)
                }
        }

        func remove(_ files: [URL]) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }

        // Debian boots through shim with Microsoft's keys, measured into the TPM, with ACPI, SMBIOS and PPI (ADR-0051).
        // Its generic kernel has tpm_crb and no tpm_tis, and binds the engine's CRB (ADR-0105).
        @Test(.timeLimit(.minutes(10)))
        func bootsLinuxWithSecureBootAndATPM() async throws {
            let environment = try #require(environment)
            let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(.edk2SecureBoot)
            let (spec, files) = try await environment.startEngineLinux(
                named: "secure-linux", image: "debian-13", firmware: .edk2SecureBoot, tpm: true,
                display: DisplaySpec(width: 1280, height: 800), running: TPMProbe.script, network: nil)
            defer { remove(files) }
            defer { environment.stop(spec) }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    let console = Self.text(of: environment.console(of: spec))
                    return console.contains("login:") && TPMProbe(console: console).isComplete
                }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
            let console = Self.text(of: environment.console(of: spec))
            Attachment.record(console, named: "\(spec.name)-console.txt")
            for line in [
                "secureboot: Secure boot enabled", "TPMEventLog=", "ACPI: SPCR: console: pl011",
                "ACPI: PCI Root Bridge [PCI0]", "OS now controls", "SMBIOS 3.1.0 present.",
                "DMI: OSMates Virtual Machine Arm64/Virtual Machine Arm64, BIOS \(firmware.version) ",
                "DMI: Memory slots populated: 1/1",
            ] {
                #expect(console.contains(line), "\(line)")
            }
            // Each disk is an NVMe controller of its own, and Linux numbers them as they come up, the boot disk either.
            #expect(
                console.contains(/nvme[0-9]+n1: p1/),
                "\(console.split(separator: "\n").filter { $0.contains("nvme") })")
            let tpm = TPMProbe(console: console)
            print("Debian's TPM: \(tpm.summary)")
            #expect(tpm["driver"] == "tpm_crb", "\(tpm.summary)")
            #expect(tpm["version"] == "2")
            #expect(tpm["banks"] == tpm["allocated"] && tpm["banks"] == tpm["logged"], "\(tpm.summary)")
            #expect(tpm["banks"]?.contains("sha256") == true, "\(tpm.summary)")
            #expect(TPMProbe.isMeasured(tpm["pcr0"]) && TPMProbe.isMeasured(tpm["pcr7"]), "\(tpm.summary)")
            #expect(tpm["ppi"] == "1.3")
            #expect(!console.contains("Bad ACPI memory layout"))
            // The firmware started the TPM, so Linux need not.
            #expect(!console.contains("starting up the TPM manually"))

            // Debian shuts down when its power button is pressed, before the worker would stop the machine.
            try environment.run(environment.cli, "vm", "stop", spec.name)
            #expect(
                try await environment.eventually(timeout: .seconds(25)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            #expect(Self.text(of: environment.console(of: spec)).contains("reboot: Power down"))

            guard case .firmware(let boot) = spec.boot, let state = boot.tpmState else {
                Issue.record("no TPM state in \(spec.boot)")
                return
            }
            let permanent = state.appending(path: "tpm2-00.permall")
            let specFile = try #require(spec.serialConsoleLog).deletingLastPathComponent().appending(path: "spec.json")

            // Linux's TPM2_Shutdown at the power off cannot save into a read-only folder, so the machine is held.
            try environment.run(environment.cli, "vm", "start", specFile.path)
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    let console = Self.text(of: environment.console(of: spec))
                    return !console.contains("reboot: Power down") && console.contains("login:")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
            #expect(chmod(state.path, 0o555) == 0)
            defer { chmod(state.path, 0o755) }
            let kept = try Data(contentsOf: permanent)
            try environment.run(environment.cli, "vm", "stop", spec.name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            let stopped = try environment.status(of: spec)?.detail ?? ""
            #expect(
                stopped.contains(
                    "turned off as by a power cut: the TPM cannot save its state to \(permanent.path): "
                        + String(cString: strerror(EACCES))), "\(stopped)")
            #expect(try Data(contentsOf: permanent) == kept, "the last state saved stays")
            #expect(chmod(state.path, 0o755) == 0)

            var saved = kept
            #expect(saved.prefix(6) == Data("OSMTPM".utf8))
            saved[saved.count - 1] ^= 0x01
            try saved.write(to: permanent)
            try environment.run(environment.cli, "vm", "start", specFile.path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .failed
                })
            let detail = try environment.status(of: spec)?.detail ?? ""
            #expect(detail.contains("The TPM's state in \(permanent.path) is damaged"), "\(detail)")
            #expect(detail.contains("Revert the machine to a snapshot"), "\(detail)")
        }

        // Ubuntu's kernel has tpm_tis and tpm_crb; start method 7 gives the TPM to tpm_crb, which starts it, as the
        // firmware without Secure Boot measures nothing (ADR-0105).
        @Test(.timeLimit(.minutes(10)))
        func findsTheTPMInUbuntu() async throws {
            let environment = try #require(environment)
            let (spec, files) = try await environment.startEngineLinux(
                named: "ubuntu-tpm", image: "ubuntu-26.04", tpm: true, running: TPMProbe.script, network: nil)
            defer { remove(files) }
            defer { environment.stop(spec) }

            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    TPMProbe(console: Self.text(of: environment.console(of: spec))).isComplete
                }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
            let console = Self.text(of: environment.console(of: spec))
            Attachment.record(console, named: "\(spec.name)-console.txt")
            let tpm = TPMProbe(console: console)
            print("Ubuntu's TPM: \(tpm.summary)")
            #expect(tpm["driver"] == "tpm_crb", "\(tpm.summary)")
            #expect(tpm["version"] == "2")
            #expect(tpm["banks"] == tpm["allocated"], "\(tpm.summary)")
            #expect(tpm["banks"]?.contains("sha256") == true, "\(tpm.summary)")
            let complaints = console.split(separator: "\n").filter {
                $0.contains("tpm_crb") && $0.contains("Firmware Bug")
            }
            #expect(complaints.isEmpty, "\(complaints)")
        }

        // The machine's spec, variables and serial log go in `directory`, a new folder of the work directory by default.

        // Hide control payloads even when the serial log ends partway through a sequence.
        static func text(of console: String) -> String {
            enum State { case text, escape, csi, string, stringEscape }
            var state = State.text
            var strings: [UInt32] = []
            var result = String.UnicodeScalarView()
            for scalar in console.unicodeScalars {
                let value = scalar.value
                if value == 0x18 || value == 0x1A {
                    strings.removeAll()
                    state = .text
                    continue
                }
                if value == 0x9C || (state == .stringEscape && value == 0x5C) {
                    if !strings.isEmpty { strings.removeLast() }
                    state = strings.isEmpty ? .text : .string
                    continue
                }
                if value == 0x1B {
                    state = strings.isEmpty ? .escape : .stringEscape
                    continue
                }
                let escaped = state == .escape || state == .stringEscape
                let start: UInt32? =
                    [0x90, 0x98, 0x9D, 0x9E, 0x9F].contains(value)
                    ? value
                    : escaped && [0x50, 0x58, 0x5D, 0x5E, 0x5F].contains(value) ? value + 0x40 : nil
                if let start {
                    strings.append(start)
                    state = .string
                    continue
                }
                if !strings.isEmpty {
                    if value == 0x07, strings.last == 0x9D { strings.removeLast() }
                    state = strings.isEmpty ? .text : .string
                    continue
                }
                if value == 0x9B || (state == .escape && value == 0x5B) {
                    state = .csi
                    continue
                }
                switch state {
                case .text:
                    if value != 0x0D { result.append(scalar) }
                case .escape:
                    if !(0x20...0x2F).contains(value) { state = .text }
                case .csi:
                    if (0x40...0x7E).contains(value) { state = .text }
                case .string, .stringEscape:
                    break
                }
            }
            return String(result)
        }
    }
}
