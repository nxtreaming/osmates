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
            try environment.run(environment.cli, "vm", "stop", spec.id.description)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.status(of: spec)?.state == .stopped
                })
        }

        // The shell finds a FAT volume on an NVMe disk, shows itself on the ramfb display, and takes commands from
        // the USB keyboard that write a file there.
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
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            #expect(try Data(contentsOf: disk).firstRange(of: Data("usb-typed".utf8)) != nil)
        }

        // Debian's cloud image boots through ACPI: the firmware gives Linux the tables instead of the device tree,
        // and Linux finds its console, the PCI root bridge and its root disk with them.
        @Test(.timeLimit(.minutes(10)))
        func bootsLinuxThroughACPI() async throws {
            let environment = try #require(environment)
            let image = try #require(GuestImage.catalog.first { $0.id == "debian-13" })
            let base = try await ImageCache().baseImage(of: image)
            let disk = environment.workDirectory.appending(path: "acpi-debian-\(UUID().uuidString.prefix(8)).img")
            try FileManager.default.copyItem(at: base.url, to: disk)
            defer { try? FileManager.default.removeItem(at: disk) }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: disk.path)
            let (spec, work) = try await makeMachine(
                named: "acpi-linux", in: environment, disks: [DiskSpec(image: disk)],
                display: DisplaySpec(width: 1280, height: 800))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: .seconds(240)) {
                    Self.text(of: environment.console(of: spec)).contains("login:")
                }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
            let console = Self.text(of: environment.console(of: spec))
            for line in [
                "ACPI: SPCR: console: pl011", "ACPI: PCI Root Bridge [PCI0]", "OS now controls", "nvme0n1: p1",
            ] {
                #expect(console.contains(line), "\(line)")
            }
        }

        private func makeMachine(
            named name: String, in environment: IntegrationEnvironment, disks: [DiskSpec] = [],
            display: DisplaySpec? = nil
        ) async throws -> (VirtualMachineSpec, URL) {
            let firmware = try await ImageCache().firmware(.edk2)
            let work = environment.workDirectory.appending(
                path: "\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let variables = work.appending(path: "variables.fd")
            try FileManager.default.copyItem(at: firmware.variables, to: variables)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: variables.path)
            let spec = VirtualMachineSpec(
                name: name, cpuCount: 2, memorySize: 1 << 30,
                boot: .firmware(FirmwareBoot(code: firmware.code, variables: variables)), disks: disks,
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
