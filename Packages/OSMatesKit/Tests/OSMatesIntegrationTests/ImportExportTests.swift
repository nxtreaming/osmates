import CryptoKit
import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing
import Virtualization

// ST-05 (ADR-0147): Linux and macOS machines from other apps come in by their disks, and a machine's disk goes out as
// RAW or qcow2. The other app's machine is made from a library machine or a clone of the macOS suite's base, which is
// deleted before its import; each import is deleted before the next. One guest at a time.
enum ImportExport {
    static let qemuImg = URL(filePath: "/opt/homebrew/bin/qemu-img")
    static let diskutil = URL(filePath: "/usr/sbin/diskutil")
    static let library = URL.applicationSupportDirectory.appending(
        path: "OSMates/Machines", directoryHint: .isDirectory)

    static func bundle(of name: String, in environment: IntegrationEnvironment) throws -> URL {
        library.appending(path: "\(try environment.info(of: name).status.id).osmate", directoryHint: .isDirectory)
    }

    static func sha256(of file: URL, bytes: UInt64? = nil) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var left = bytes ?? .max
        while left > 0, let data = try handle.read(upToCount: Int(min(left, 4 << 20))), !data.isEmpty {
            hash.update(data: data)
            left -= UInt64(data.count)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // A disk of a MiB of each byte value in turn, `mebibytes` long.
    static func patterned(_ url: URL, mebibytes: Int) throws -> String {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        for index in 0..<mebibytes {
            try handle.write(contentsOf: Data(repeating: UInt8(truncatingIfNeeded: index &* 37 &+ 1), count: 1 << 20))
        }
        return try sha256(of: url)
    }

    static func decoded<Value: Decodable>(_ type: Value.Type, from output: String) throws -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(output.utf8))
    }
}

extension IntegrationTests {
    @Suite(
        .serialized,
        .enabled(
            if: FileManager.default.fileExists(atPath: ImportExport.qemuImg.path), "Needs Homebrew's qemu-img."))
    struct LinuxImport {
        let environment = IntegrationEnvironment.current

        // What the source machine says of itself: its SSH host key and cloud-init's instance.
        struct Identity: Equatable {
            var hostKey: String
            var instance: String
        }

        // A library Debian 13 started once, so cloud-init gave it its MAC address and host keys, then shut down.
        func source(
            _ prefix: String, prepare: (String) async throws -> Void = { _ in }, in environment: IntegrationEnvironment
        ) async throws -> (name: String, mac: MACAddress, identity: Identity, disk: URL) {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let identity = Identity(
                hostKey: try environment.guestOutput(
                    name, "/bin/sh", "-c", "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"),
                instance: try environment.guestOutput(name, "cat", "/var/lib/cloud/data/instance-id"))
            try await prepare(name)
            _ = try environment.guestOutput(name, "sync")
            try await environment.stopsAndWaits(name)
            let mac = try #require(try environment.info(of: name).configuration?.network?.macAddress)
            let disk = environment.workDirectory.appending(path: "\(name).img")
            try? FileManager.default.removeItem(at: disk)
            try FileManager.default.copyItem(
                at: try ImportExport.bundle(of: name, in: environment).appending(path: "disk.img"), to: disk)
            return (name, mac, identity, disk)
        }

        func importCheck(_ folder: URL, in environment: IntegrationEnvironment) throws -> ImportSurvey {
            try ImportExport.decoded(
                ImportSurvey.self,
                from: try environment.run(environment.cli, "vm", "import", "--check", folder.path, "--json"))
        }

        @Test(.timeLimit(.minutes(30)))
        func importsAPreparedVMDKFolder() async throws {
            let environment = try #require(environment)
            let source = try await source("it-vmdk", in: environment)
            let folder = environment.workDirectory.appending(path: "\(source.name)-vmx", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try environment.run(
                ImportExport.qemuImg, "convert", "-f", "raw", "-O", "vmdk", "-o", "subformat=twoGbMaxExtentSparse",
                source.disk.path, folder.appending(path: "Debian.vmdk").path, timeout: .seconds(1200))
            let data = environment.workDirectory.appending(path: "\(source.name)-data.img")
            let dataSHA = try ImportExport.patterned(data, mebibytes: 64)
            try environment.run(
                ImportExport.qemuImg, "convert", "-f", "raw", "-O", "vmdk", data.path,
                folder.appending(path: "Data.vmdk").path)
            try ImportFixtures.vmx(
                name: "Debian", uuidBIOS: nil, disks: [.init("nvme0:0", "Debian.vmdk"), .init("nvme0:1", "Data.vmdk")],
                tpm: false, generatedMACAddress: source.mac.description
            ).write(to: folder.appending(path: "Debian.vmx"))
            try FileManager.default.removeItem(at: source.disk)
            try FileManager.default.removeItem(at: data)
            environment.remove(source.name)

            let survey = try importCheck(folder, in: environment)
            #expect(survey.system == .linux && survey.disk.controller == .nvme && survey.macAddress == source.mac)
            #expect(survey.otherDisks.map(\.file) == ["Data.vmdk"])
            let name = "it-vmdk-in-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "import", folder.path, "--name", name, "--user", "osmates",
                timeout: .seconds(1800))
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(600))
            let info = try environment.info(of: name)
            #expect(info.configuration?.network?.macAddress == source.mac && info.configuration?.diskBus == .nvme)
            #expect(info.dataDisks?.map(\.number) == [2])
            let address = try environment.guestOutput(
                name, "/bin/sh", "-c", "ip -4 -o addr show scope global | head -1")
            #expect(!address.isEmpty, "the network came up on the kept MAC address")
            #expect(
                try environment.guestOutput(
                    name, "/bin/sh", "-c", "head -c 67108864 /dev/nvme1n1 | sha256sum | cut -c1-64")
                    == dataSHA)
            #expect(
                try environment.guestOutput(name, "/bin/sh", "-c", "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
                    == source.identity.hostKey)
            #expect(
                try environment.guestOutput(name, "cat", "/var/lib/cloud/data/instance-id") == source.identity.instance)
            #expect(try environment.guestOutput(name, "/bin/sh", "-c", "blkid -L cidata || true").isEmpty, "no seed")
            #expect(try environment.guestOutput(name, "/bin/sh", "-c", "blkid -L OSMATES || true").isEmpty == false)
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(600))
            #expect(
                try environment.guestOutput(name, "/bin/sh", "-c", "blkid -L OSMATES || true").isEmpty,
                "the disc stays off once the agent answered in the run before")
        }

        static let rootPassword = "Import-Root-7429"

        // No agent, a console password: the person runs the hint's command at the console here.
        @Test(.timeLimit(.minutes(40)))
        func importsAnUnpreparedQCOW2Bundle() async throws {
            let environment = try #require(environment)
            let source = try await source(
                "it-qcow2",
                prepare: { name in
                    _ = try environment.guestOutput(
                        name, "/bin/sh", "-c", "echo 'root:\(Self.rootPassword)' | chpasswd")
                    _ = try environment.exec(
                        name,
                        [
                            "/bin/sh", "-c",
                            "setsid sh -c 'sleep 2; systemctl disable osmates-agent; rm -f /usr/local/bin/osmates-agent "
                                + "/etc/systemd/system/osmates-agent.service; sync' > /dev/null 2>&1 < /dev/null &",
                        ])
                    try await Task.sleep(for: .seconds(6))
                }, in: environment)
            let folder = environment.workDirectory.appending(path: "\(source.name)-bundle", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: folder.appending(path: "Data", directoryHint: .isDirectory), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try environment.run(
                ImportExport.qemuImg, "convert", "-c", "-f", "raw", "-O", "qcow2", source.disk.path,
                folder.appending(path: "Data/disk.qcow2").path, timeout: .seconds(1800))
            try ImportFixtures.machinePlist(
                name: "Debian", uuid: nil, drives: [.init("disk.qcow2", interface: "VirtIO")], tpm: false,
                macAddress: source.mac.description
            ).write(to: folder.appending(path: "config.plist"))
            try FileManager.default.removeItem(at: source.disk)
            environment.remove(source.name)

            let name = "it-qcow2-in-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(environment.cli, "vm", "import", folder.path, "--name", name, timeout: .seconds(1800))
            defer { environment.remove(name) }
            let failure = environment.failure(["vm", "start", name, "--wait", "agent"])
            #expect(failure?.contains(AgentDisc.linuxInstallCommand) == true, "\(failure ?? "it answered")")
            #expect(try environment.info(of: name).agentNeverAnswered)
            try environment.run(environment.cli, "vm", "type", name, "root")
            try environment.run(environment.cli, "vm", "key", name, "return")
            try await Task.sleep(for: .seconds(3))
            try environment.run(environment.cli, "vm", "type", name, Self.rootPassword)
            try environment.run(environment.cli, "vm", "key", name, "return")
            try await Task.sleep(for: .seconds(3))
            try environment.run(environment.cli, "vm", "type", name, AgentDisc.linuxInstallCommand)
            try environment.run(environment.cli, "vm", "key", name, "return")
            #expect(
                try await environment.eventually(timeout: .seconds(90), every: .seconds(2)) {
                    (try? environment.guestOutput(name, "true")) == ""
                })
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(600))
            #expect(try environment.guestOutput(name, "/bin/sh", "-c", "blkid -L OSMATES || true").isEmpty)
        }

        @Test(.timeLimit(.minutes(40)))
        func importsAnASIFAppleBundle() async throws {
            let environment = try #require(environment)
            let source = try await source("it-asif", in: environment)
            let folder = environment.workDirectory.appending(path: "\(source.name)-bundle", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: folder.appending(path: "Data", directoryHint: .isDirectory), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try environment.run(
                ImportExport.diskutil, "image", "create", "from", "--format", "ASIF", source.disk.path,
                folder.appending(path: "Data/disk.asif").path, timeout: .seconds(1800))
            try ImportFixtures.applePlist(
                system: "Linux", name: "Debian", drives: [.init("disk.asif")], macAddress: source.mac.description
            ).write(to: folder.appending(path: "config.plist"))
            try FileManager.default.removeItem(at: source.disk)
            environment.remove(source.name)

            let survey = try importCheck(folder, in: environment)
            #expect(survey.system == .linux && survey.disk.format == .asif && survey.disk.virtualSize == nil)
            let name = "it-asif-in-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "import", folder.path, "--name", name, "--user", "osmates",
                timeout: .seconds(2400))
            defer { environment.remove(name) }
            #expect(try environment.info(of: name).configuration?.diskSize == 8 << 30)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(600))
        }

        @Test(.timeLimit(.minutes(20)))
        func refusesABootEntryOnlyDisk() async throws {
            let environment = try #require(environment)
            let source = try await source(
                "it-entry",
                prepare: { name in
                    _ = try environment.guestOutput(
                        name, "/bin/sh", "-c", "mv /boot/efi/EFI/BOOT /boot/efi/EFI/BOOT.off")
                }, in: environment)
            defer { try? FileManager.default.removeItem(at: source.disk) }
            environment.remove(source.name)
            let failure = environment.failure(["vm", "import", "--check", source.disk.path])
            #expect(failure?.contains("--force-extra-removable") == true, "\(failure ?? "it was taken")")
        }
    }

    @Suite(
        .serialized,
        .enabled(if: MacOSBase.Settings.current.base != nil, "Set OSMATES_MACOS_BASE to the macOS suite's base."))
    struct MacOSImport {
        let environment = IntegrationEnvironment.current

        // A stopped clone of the base, whose files the other app's folder takes, deleted before the import.
        func files(_ prefix: String, in environment: IntegrationEnvironment) throws -> (
            disk: URL, model: URL, auxiliary: URL
        ) {
            let base = try #require(MacOSBase.Settings.current.base)
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(environment.cli, "vm", "clone", base, name)
            defer { environment.remove(name) }
            let bundle = try ImportExport.bundle(of: name, in: environment)
            let folder = environment.workDirectory.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copies = (
                disk: folder.appending(path: "disk.img"), model: folder.appending(path: "hardware-model.bin"),
                auxiliary: folder.appending(path: "auxiliary-storage.bin")
            )
            try FileManager.default.copyItem(at: bundle.appending(path: "disk.img"), to: copies.disk)
            try FileManager.default.copyItem(at: bundle.appending(path: "hardware-model.bin"), to: copies.model)
            try FileManager.default.copyItem(at: bundle.appending(path: "auxiliary-storage.bin"), to: copies.auxiliary)
            return copies
        }

        func bootsToItsAgent(_ name: String, in environment: IntegrationEnvironment) throws {
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(900))
            #expect(try environment.guestOutput(name, "/usr/bin/sw_vers", "-productName") == "macOS")
            try environment.run(environment.cli, "vm", "stop", name, timeout: .seconds(300))
        }

        @Test(.timeLimit(.minutes(60)))
        func importsAVMBundleKeepingItsIdentifier() throws {
            let environment = try #require(environment)
            let files = try files("it-mac-bundle", in: environment)
            let folder = environment.workDirectory.appending(path: "VM-\(UUID().uuidString.prefix(6)).bundle")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.moveItem(at: files.disk, to: folder.appending(path: "Disk.img"))
            try FileManager.default.moveItem(at: files.model, to: folder.appending(path: "HardwareModel"))
            try FileManager.default.moveItem(at: files.auxiliary, to: folder.appending(path: "AuxiliaryStorage"))
            let identifier = VZMacMachineIdentifier().dataRepresentation
            try identifier.write(to: folder.appending(path: "MachineIdentifier"))

            let name = "it-mac-keep-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(environment.cli, "vm", "import", folder.path, "--name", name, timeout: .seconds(2400))
            defer { environment.remove(name) }
            let bundle = try ImportExport.bundle(of: name, in: environment)
            #expect(try Data(contentsOf: bundle.appending(path: "machine-identifier.bin")) == identifier)
            #expect(try environment.info(of: name).configuration?.imported?.identity == .kept)
            try bootsToItsAgent(name, in: environment)
        }

        @Test(.timeLimit(.minutes(60)))
        func importsAnAppleBackendBundleWithANewIdentity() throws {
            let environment = try #require(environment)
            let files = try files("it-mac-plist", in: environment)
            let folder = environment.workDirectory.appending(path: "Mac-\(UUID().uuidString.prefix(6))-bundle")
            try FileManager.default.createDirectory(
                at: folder.appending(path: "Data", directoryHint: .isDirectory), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.moveItem(at: files.disk, to: folder.appending(path: "Data/disk.img"))
            try FileManager.default.moveItem(at: files.auxiliary, to: folder.appending(path: "Data/AuxiliaryStorage"))
            try ImportFixtures.applePlist(
                hardwareModel: try Data(contentsOf: files.model),
                machineIdentifier: VZMacMachineIdentifier().dataRepresentation
            ).write(to: folder.appending(path: "config.plist"))

            let name = "it-mac-new-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "import", folder.path, "--name", name, "--new-identity", timeout: .seconds(2400))
            defer { environment.remove(name) }
            let identifier = try ImportExport.bundle(of: name, in: environment).appending(
                path: "machine-identifier.bin")
            #expect(!FileManager.default.fileExists(atPath: identifier.path), "the first start makes one")
            try bootsToItsAgent(name, in: environment)
            #expect(FileManager.default.fileExists(atPath: identifier.path))
        }
    }

    @Suite(
        .serialized,
        .enabled(
            if: FileManager.default.fileExists(atPath: ImportExport.qemuImg.path), "Needs Homebrew's qemu-img."))
    struct DiskExport {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(40)))
        func exportsRAWAndQCOW2AndBringsThemBack() async throws {
            let environment = try #require(environment)
            let name = "it-export-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            try await environment.stopsAndWaits(name)
            let raw = environment.workDirectory.appending(path: "\(name).img")
            let qcow2 = environment.workDirectory.appending(path: "\(name).qcow2")
            defer {
                try? FileManager.default.removeItem(at: raw)
                try? FileManager.default.removeItem(at: qcow2)
            }
            let rawResult = try ImportExport.decoded(
                DiskExportResult.self,
                from: try environment.run(
                    environment.cli, "vm", "export", name, raw.path, "--json", timeout: .seconds(1200)))
            #expect(rawResult.format == .raw && rawResult.virtualSize == 8 << 30)
            let source = try ImportExport.bundle(of: name, in: environment).appending(path: "disk.img")
            #expect(try ImportExport.sha256(of: raw) == ImportExport.sha256(of: source))
            try environment.run(
                environment.cli, "vm", "export", name, qcow2.path, "--format", "qcow2", timeout: .seconds(1200))
            let check = try environment.run(ImportExport.qemuImg, "check", "-f", "qcow2", qcow2.path)
            #expect(check.contains("No errors were found"), "\(check)")
            #expect(
                environment.failure(["vm", "export", name, raw.path])?.contains("--replace") == true,
                "an existing file without --replace")
            environment.remove(name)

            let back = "\(name)-qcow2"
            try environment.run(
                environment.cli, "vm", "import", qcow2.path, "--name", back, "--user", "osmates",
                timeout: .seconds(1800))
            try environment.run(environment.cli, "vm", "start", back, "--wait", "agent", timeout: .seconds(600))
            environment.remove(back)

            let fresh = "\(name)-raw"
            try environment.run(environment.cli, "vm", "create", fresh, "--image", raw.path, timeout: .seconds(1800))
            defer { environment.remove(fresh) }
            try environment.run(environment.cli, "vm", "start", fresh, "--wait", "agent", timeout: .seconds(600))
            #expect(
                !(try environment.guestOutput(fresh, "/bin/sh", "-c", "ip -4 -o addr show scope global | head -1"))
                    .isEmpty)
        }

        // Control-C cancels the job; the file the command made goes with it.
        @Test(.timeLimit(.minutes(20)))
        func aCancelledExportLeavesNoFile() async throws {
            let environment = try #require(environment)
            let name = "it-export-cut-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            defer { environment.remove(name) }
            let file = environment.workDirectory.appending(path: "\(name).qcow2")
            let export = Process()
            export.executableURL = environment.cli
            export.arguments = ["vm", "export", name, file.path, "--format", "qcow2"]
            export.standardOutput = FileHandle.nullDevice
            export.standardError = FileHandle.nullDevice
            try export.run()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            func exportJob() throws -> JobStatus? {
                try decoder.decode(
                    [JobStatus].self, from: Data(environment.run(environment.cli, "job", "list", "--json").utf8)
                ).last { $0.kind == .exportDisk && $0.machine == name }
            }
            #expect(
                try await environment.eventually(timeout: .seconds(60), every: .milliseconds(20)) {
                    try exportJob()?.state == .running
                })
            #expect(FileManager.default.fileExists(atPath: file.path))
            kill(export.processIdentifier, SIGINT)
            #expect(try await environment.eventually(timeout: .seconds(60)) { !export.isRunning })
            // The CLI ends an interrupted command by its signal, which a shell shows as 130.
            #expect(export.terminationReason == .uncaughtSignal && export.terminationStatus == SIGINT)
            #expect(try await environment.eventually(timeout: .seconds(60)) { try exportJob()?.state == .cancelled })
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }
}
