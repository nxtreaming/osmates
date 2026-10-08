import Foundation
import OSMatesDomain
import OSMatesImages
import Testing

// OSMates' own engine on Hypervisor.framework (ADR-0018) runs EDK2 from Debian's archive.
extension IntegrationTests {
    @Suite struct HypervisorEngine {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(10)))
        func bootsUEFIFirmwareToItsShell() async throws {
            let environment = try #require(environment)
            let firmware = try await ImageCache().firmware(.edk2)
            let (spec, work) = try await makeMachine(named: "uefi-shell", in: environment)
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)

            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    environment.console(of: spec).contains("Shell>")
                }, "\(environment.console(of: spec).suffix(2000))")
            #expect(environment.console(of: spec).contains("UEFI firmware (version \(firmware.version)"))
            // The firmware ignores the power button, so the worker stops the machine after its 30 seconds.
            try environment.run(environment.cli, "vm", "stop", spec.id.description)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
        }

        // The shell's reset command resets the machine through PSCI; the firmware starts again, and the keyboard
        // still types.
        @Test(.timeLimit(.minutes(10)))
        func resetsAndBootsAgain() async throws {
            let environment = try #require(environment)
            let (spec, work) = try await makeMachine(
                named: "uefi-reset", in: environment, display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    Self.text(of: environment.console(of: spec)).hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1000))")
            try environment.run(environment.cli, "vm", "type", spec.name, "reset\n")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let text = Self.text(of: environment.console(of: spec))
                    return text.components(separatedBy: "UEFI firmware (version").count == 3
                        && text.hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(1500))")
            #expect(try environment.status(of: spec)?.state == .running)

            for line in ["set OSMATESKEY after", "echo %OSMATESKEY%-reset"] {
                try environment.run(environment.cli, "vm", "type", spec.name, line + "\n")
            }
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    Self.text(of: environment.console(of: spec)).contains("\nafter-reset")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(500))")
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
            let (spec, work) = try await makeMachine(
                named: "uefi-devices", in: environment, disks: [DiskSpec(image: disk)],
                display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let text = Self.text(of: environment.console(of: spec))
                    return text.contains("/NVMe(") && text.hasSuffix("Shell> ")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")

            // The typed lines hold %OSMATESKEY%, so only the file reads usb-typed.
            for line in ["set OSMATESKEY usb", "echo %OSMATESKEY%-typed >a fs0:\\typed.txt", "type fs0:\\typed.txt"] {
                try environment.run(environment.cli, "vm", "type", spec.name, line + "\n")
            }
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    Self.text(of: environment.console(of: spec)).contains("\nusb-typed")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(500))")

            let screenshot = work.appending(path: "screen.png")
            try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", screenshot.path)
            #expect(try ScreenText.recognize(in: screenshot).contains("usb-typed"))

            try environment.run(environment.cli, "vm", "stop", spec.name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            #expect(try Data(contentsOf: disk).firstRange(of: Data("usb-typed".utf8)) != nil)
        }

        // The firmware reads a file from a UDF disc in the USB DVD-ROM drive, which is on the fourth root hub port:
        // after the keyboard, the tablet and the serial port.
        @Test(.timeLimit(.minutes(10)))
        func readsAnOpticalDiscFromItsUSBDrive() async throws {
            let environment = try #require(environment)
            let contents = environment.workDirectory.appending(
                path: "uefi-disc-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            let disc = contents.appendingPathExtension("iso")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: contents) }
            defer { try? FileManager.default.removeItem(at: disc) }
            try Data("optical-disc-read\n".utf8).write(to: contents.appending(path: "hello.txt"))
            try environment.run(
                URL(filePath: "/usr/bin/hdiutil"), "makehybrid", "-quiet", "-ov", "-udf", "-udf-volume-name", "OSMATES",
                "-o", disc.path, contents.path)
            let (spec, work) = try await makeMachine(
                named: "uefi-disc", in: environment, disks: [.opticalDisc(disc)],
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
        }

        // Ubuntu, whose kernel has the NCM driver, takes an address from vmnet through the USB network adapter and
        // reaches its gateway; a cloud-init seed has it say so on the serial console.
        @Test(.timeLimit(.minutes(15)))
        func joinsItsNetworkThroughTheUSBAdapter() async throws {
            let environment = try #require(environment)
            let image = try #require(GuestImage.catalog.first { $0.id == "ubuntu-26.04" })
            let base = try await ImageCache().baseImage(of: image)
            let name = "uefi-network-\(UUID().uuidString.prefix(8))"
            let disk = environment.workDirectory.appending(path: "\(name).img")
            let seed = environment.workDirectory.appending(path: "\(name)-seed", directoryHint: .isDirectory)
            let disc = seed.appendingPathExtension("iso")
            defer {
                for file in [disk, seed, disc] {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            try FileManager.default.copyItem(at: base.url, to: disk)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: disk.path)
            try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
            let probe =
                "{ echo NETPROBE-BEGIN; ip -br addr; "
                + "ping -c 1 -W 5 $(ip route | awk '/^default/ { print $3 }'); echo NETPROBE-END; } > /dev/ttyAMA0 2>&1"
            try Data("#cloud-config\nruncmd:\n  - [ sh, -c, \"\(probe)\" ]\n".utf8)
                .write(to: seed.appending(path: "user-data"))
            try Data("instance-id: \(name)\nlocal-hostname: network\n".utf8).write(
                to: seed.appending(path: "meta-data"))
            try environment.run(
                URL(filePath: "/usr/bin/hdiutil"), "makehybrid", "-quiet", "-ov", "-iso", "-joliet",
                "-default-volume-name", "cidata", "-o", disc.path, seed.path)
            let address = try #require(MACAddress("02:05:a7:de:00:ee"))
            let (spec, work) = try await makeMachine(
                named: "uefi-network", in: environment,
                disks: [DiskSpec(image: disk), DiskSpec(image: disc, readOnly: true)],
                network: .nat(macAddress: address))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    environment.console(of: spec).contains("NETPROBE-END")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")
            let console = Self.text(of: environment.console(of: spec))
            let report = console.split(separator: "NETPROBE-BEGIN").last.map(String.init) ?? ""
            // The interface is named after the address of the machine's spec, and has one of vmnet's.
            #expect(report.contains(/enx0205a7de00ee +UP +192\.168\.\d+\.\d+\/24/), "\(report)")
            #expect(report.contains("1 received"), "\(report)")
        }

        // Debian boots through shim with Microsoft's keys, measured into the TPM, and finds its devices through ACPI.
        @Test(.timeLimit(.minutes(10)))
        func bootsLinuxWithSecureBootAndATPM() async throws {
            let environment = try #require(environment)
            let image = try #require(GuestImage.catalog.first { $0.id == "debian-13" })
            let base = try await ImageCache().baseImage(of: image)
            let disk = environment.workDirectory.appending(path: "acpi-debian-\(UUID().uuidString.prefix(8)).img")
            try FileManager.default.copyItem(at: base.url, to: disk)
            defer { try? FileManager.default.removeItem(at: disk) }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: disk.path)
            let (spec, work) = try await makeMachine(
                named: "secure-linux", in: environment, firmware: .edk2SecureBoot, disks: [DiskSpec(image: disk)],
                display: DisplaySpec(width: 1280, height: 800), tpm: true)
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(240)) {
                    Self.text(of: environment.console(of: spec)).contains("login:")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
            let console = Self.text(of: environment.console(of: spec))
            for line in [
                "secureboot: Secure boot enabled", "TPMEventLog=", "ACPI: SPCR: console: pl011",
                "ACPI: PCI Root Bridge [PCI0]", "OS now controls", "nvme0n1: p1", "tpm_tis MSFT0101:00: 2.0 TPM",
            ] {
                #expect(console.contains(line), "\(line)")
            }
            // The firmware started the TPM, so Linux need not.
            #expect(!console.contains("starting up the TPM manually"))

            // Debian shuts down when its power button is pressed, before the worker would stop the machine.
            try environment.run(environment.cli, "vm", "stop", spec.name)
            #expect(
                try await environment.eventually(timeout: .seconds(25)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            #expect(Self.text(of: environment.console(of: spec)).contains("reboot: Power down"))
        }

        private func makeMachine(
            named name: String, in environment: IntegrationEnvironment, firmware package: FirmwarePackage = .edk2,
            disks: [DiskSpec] = [], network: NetworkAttachment? = nil, display: DisplaySpec? = nil, tpm: Bool = false
        ) async throws -> (VirtualMachineSpec, URL) {
            let firmware = try await ImageCache().firmware(package)
            let work = environment.workDirectory.appending(
                path: "\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let variables = work.appending(path: "variables.fd")
            try FileManager.default.copyItem(at: firmware.variables, to: variables)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: variables.path)
            let spec = VirtualMachineSpec(
                name: name, cpuCount: 2, memorySize: 1 << 30,
                boot: .firmware(
                    FirmwareBoot(
                        code: firmware.code, variables: variables,
                        tpmState: tpm ? work.appending(path: "tpm", directoryHint: .isDirectory) : nil)),
                disks: disks, network: network,
                display: display, serialConsoleLog: work.appending(path: "serial.log"))
            try JSONEncoder().encode(spec).write(to: work.appending(path: "spec.json"))
            return (spec, work)
        }

        // The console without its terminal escape sequences and carriage returns.
        private static func text(of console: String) -> String {
            console.replacing(#/\x1B\[[0-9;:=?]*[A-Za-z]/#, with: "").replacingOccurrences(of: "\r", with: "")
        }
    }
}
