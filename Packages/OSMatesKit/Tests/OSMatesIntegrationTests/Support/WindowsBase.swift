import CryptoKit
import Darwin
import Foundation
import OSMatesDomain
import OSMatesImages
import OSMatesTesting

// A library machine named like a base, or a bundle with a base's manifest that `vm list` does not show (ADR-0055).
struct WindowsBase {
    var name: String
    var bundle: MachineBundle
    var listed: ListedMachine?
    // Nil while the base is unfinished.
    var manifest: Result<WindowsBaseManifest, any Error>?
    var runningClones: [String]

    var isRunning: Bool { listed.map { !$0.status.state.isFinal } ?? false }

    var readableManifest: WindowsBaseManifest? {
        guard case .success(let manifest) = manifest else { return nil }
        return manifest
    }
}

struct WindowsLibrary {
    static let folder = IntegrationTests.CloudImages.library

    var listing: LibraryListing
    var bases: [WindowsBase]
    var machines: [WindowsBaseManifest.LibraryMachine]

    static func read(_ environment: IntegrationEnvironment) throws -> WindowsLibrary {
        let listing = try environment.listing()
        var bases: [WindowsBase] = []
        var machines: [WindowsBaseManifest.LibraryMachine] = []
        for listed in listing.machines {
            let bundle = MachineBundle(library: folder, id: listed.id)
            let manifest = Self.manifest(in: bundle)
            let machine = WindowsBaseManifest.LibraryMachine(listed, hasManifest: manifest != nil)
            machines.append(machine)
            guard machine.isBase || machine.isUnfinishedBase else { continue }
            let clones = listing.machines.filter {
                $0.configuration?.origin?.machine == listed.id && !$0.status.state.isFinal
            }
            bases.append(
                WindowsBase(
                    name: listed.status.name, bundle: bundle, listed: listed, manifest: manifest,
                    runningClones: clones.map(\.status.name)))
        }
        let listedIDs = Set(listing.machines.map { $0.id.description })
        let bundles =
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for url in bundles where url.pathExtension == MachineBundle.pathExtension {
            let bundle = MachineBundle(url: url)
            guard !listedIDs.contains(url.deletingPathExtension().lastPathComponent),
                case .success(let manifest)? = Self.manifest(in: bundle),
                WindowsBaseManifest.isBaseName(manifest.name)
            else { continue }
            bases.append(
                WindowsBase(
                    name: manifest.name, bundle: bundle, listed: nil, manifest: .success(manifest), runningClones: []))
        }
        return WindowsLibrary(listing: listing, bases: bases, machines: machines)
    }

    func base(named name: String) -> WindowsBase? {
        bases.first { $0.name == name }
    }

    func base(withID id: VirtualMachineID) -> WindowsBase? {
        bases.first { $0.listed?.id == id }
    }

    func reasons(
        _ base: WindowsBase, against inputs: WindowsBaseManifest.Inputs, in environment: IntegrationEnvironment
    )
        -> [String]
    {
        switch base.manifest {
        case nil:
            return ["\(base.name) is unfinished: make windows-base did not write its manifest"]
        case .failure(let error):
            return [String(describing: error)]
        case .success(let manifest):
            do {
                return manifest.staleness(
                    against: inputs, observed: try observed(base, manifest, environment), now: .now)
            } catch {
                return ["\(base.name)'s bundle cannot be read: \(error)"]
            }
        }
    }

    func candidates(against inputs: WindowsBaseManifest.Inputs, in environment: IntegrationEnvironment)
        -> [WindowsBaseManifest.Candidate]
    {
        bases.map {
            WindowsBaseManifest.Candidate(
                name: $0.name, inputs: $0.readableManifest?.inputs,
                reasons: reasons($0, against: inputs, in: environment), isRunning: $0.isRunning,
                runningClones: $0.runningClones)
        }
    }

    func observed(_ base: WindowsBase, _ manifest: WindowsBaseManifest, _ environment: IntegrationEnvironment) throws
        -> WindowsBaseManifest.Observed
    {
        let configuration =
            base.listed?.configuration
            ?? (try? MachineConfiguration.decode(Data(contentsOf: base.bundle.configuration)))
        let snapshots: [String]
        if base.listed != nil {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            snapshots = try decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", base.name, "--json").utf8)
            ).map(\.record.name)
        } else {
            snapshots = []
        }
        return WindowsBaseManifest.Observed(
            isListed: base.listed != nil, firmwareCode: try Self.sha256(of: base.bundle.firmwareCode),
            machine: configuration.map(WindowsBaseManifest.Machine.init) ?? manifest.inputs.machine,
            files: try Self.stamps(of: base.bundle), snapshots: snapshots)
    }

    // Unlisted bundles go with FileManager, since osmatesd cannot read them.
    func retain(_ current: String, in environment: IntegrationEnvironment) {
        let retention = WindowsBaseManifest.retention(of: machines, current: current)
        for name in retention.deleted {
            print("Windows: deleting \(name), which is not the base this tree uses.")
            environment.delete(name)
        }
        for base in bases where base.listed == nil {
            print("Windows: removing the bundle of \(base.name), which this tree cannot list: \(base.bundle.url.path)")
            try? FileManager.default.removeItem(at: base.bundle.url)
        }
    }

    static func manifest(in bundle: MachineBundle) -> Result<WindowsBaseManifest, any Error>? {
        let url = bundle.url.appending(path: WindowsBaseManifest.fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return Result { try WindowsBaseManifest.decode(data) }
    }

    static func write(_ manifest: WindowsBaseManifest, to bundle: MachineBundle) throws {
        try manifest.encoded().write(to: bundle.url.appending(path: WindowsBaseManifest.fileName), options: .atomic)
    }

    // A clone that listed other devices marks its base, which the next make windows-base makes again.
    static func mark(_ base: WindowsBase, _ lines: [String]) throws {
        guard case .success(var manifest)? = manifest(in: base.bundle) else { return }
        manifest.hardwareChanged = WindowsBaseManifest.HardwareChange(seenAt: .now, tree: tree(), lines: lines)
        try write(manifest, to: base.bundle)
    }

    static func markUsed(_ base: WindowsBase) throws {
        guard case .success(var manifest)? = manifest(in: base.bundle) else { return }
        manifest.usedAt = .now
        try write(manifest, to: base.bundle)
    }

    // What a start writes: a base that keeps them as they were was never started.
    static func stamps(of bundle: MachineBundle) throws -> [String: WindowsBaseManifest.FileStamp] {
        var stamps: [String: WindowsBaseManifest.FileStamp] = [:]
        for file in [bundle.rootDisk, bundle.variableStore] {
            stamps[file.lastPathComponent] = try stamp(of: file)
        }
        return stamps
    }

    static func stamp(of file: URL) throws -> WindowsBaseManifest.FileStamp {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return WindowsBaseManifest.FileStamp(
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            modified: attributes[.modificationDate] as? Date ?? .distantPast)
    }

    static func allocatedBytes(of files: [URL]) -> UInt64 {
        files.reduce(0) { total, file in
            let size = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
            return total + UInt64(size ?? 0)
        }
    }

    // ATTR_CMNEXT_PRIVATESIZE: the bytes deleting the file would free, which leaves out blocks it shares with a clone
    // or a snapshot (getattrlist(2)).
    static func unsharedBytes(of file: URL) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        let offset = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        var reply = [UInt8](repeating: 0, count: offset + MemoryLayout<off_t>.size)
        let status = reply.withUnsafeMutableBytes {
            getattrlist(file.path, &request, $0.baseAddress, $0.count, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        }
        guard status == 0 else { return nil }
        return reply.withUnsafeBytes { reply in
            let returned = reply.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: attribute_set_t.self)
            guard returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return nil }
            return UInt64(reply.loadUnaligned(fromByteOffset: offset, as: off_t.self))
        }
    }

    static func sha256(of file: URL) throws -> String {
        try IntegrationTests.Windows.digest(of: file).map { String(format: "%02x", $0) }.joined()
    }

    static func inputs(iso: URL) async throws -> WindowsBaseManifest.Inputs {
        try await inputs(iso: WindowsBaseManifest.Media(name: iso.lastPathComponent, sha256: sha256(of: iso)))
    }

    // The ISO, the firmware a creation gets now, and the tree's variable store, answer disc and machine defaults.
    static func inputs(iso: WindowsBaseManifest.Media) async throws -> WindowsBaseManifest.Inputs {
        let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(.edk2SecureBoot)
        let scale = MachineTemplate.windows.display?.scale ?? 1
        return WindowsBaseManifest.Inputs(
            iso: iso,
            firmware: WindowsBaseManifest.Firmware(version: firmware.version, sha256: try sha256(of: firmware.code)),
            variableStore: try WindowsBaseManifest.variableStoreDigest(template: Data(contentsOf: firmware.variables)),
            answerDisc: WindowsBaseManifest.AnswerDisc(password: IntegrationTests.Windows.password, scale: scale)
                .digest,
            machine: .windows)
    }

    // The commit the tests were built from, and "+" when the checkout has changes.
    static func tree() -> String {
        let git = URL(filePath: "/usr/bin/git")
        let repository = IntegrationEnvironment.repository.path
        let head = (try? IntegrationEnvironment.run(git, ["-C", repository, "rev-parse", "--short", "HEAD"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let changes = try? IntegrationEnvironment.run(
            git, ["-C", repository, "status", "--porcelain", "--untracked-files=no"])
        return (head ?? "unknown") + (changes?.isEmpty == false ? "+" : "")
    }

    // The PCI, USB, ACPI, HID, SCSI and display devices Windows lists, by class, first hardware ID and location: no
    // instance ID and no serial, which a clone has its own of (ADR-0039).
    static let inventory = """
        $d = @(Get-PnpDevice -PresentOnly | ? { $_.InstanceId -match '^(ACPI|PCI|USB|HID|SCSI|DISPLAY)\\\\' }); \
        $l = @{}; $d | Get-PnpDeviceProperty -KeyName DEVPKEY_Device_LocationInfo -ErrorAction SilentlyContinue | \
        % { $l[$_.InstanceId] = $_.Data }; $d | % { $_.Class + '|' + @($_.HardwareID)[0] + '|' + $l[$_.InstanceId] }
        """

    // Right after the first logon a device may still be installing, so the list counts once two reads 15 seconds
    // apart agree.
    static func devices(of name: String, in environment: IntegrationEnvironment) async throws -> [String] {
        let deadline = ContinuousClock.now + .seconds(180)
        var last: [String]?
        while true {
            let output = try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", inventory)
            let lines = output.map {
                $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter {
                    !$0.isEmpty
                }.sorted()
            }
            if let lines, !lines.isEmpty, lines == last { return lines }
            last = lines ?? last
            guard ContinuousClock.now + .seconds(15) < deadline else {
                throw CommandFailure(
                    command: "Get-PnpDevice", output: "\(name)'s devices did not settle in 180 s: \(last ?? [])")
            }
            try await Task.sleep(for: .seconds(15))
        }
    }
}
