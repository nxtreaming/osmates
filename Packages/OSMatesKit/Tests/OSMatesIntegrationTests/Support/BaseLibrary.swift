import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting

// Also a bundle with a base's manifest that `vm list` does not show (ADR-0055, ADR-0112).
struct LibraryBase<Manifest: IntegrationBaseManifest> {
    var name: String
    var bundle: MachineBundle
    var listed: ListedMachine?
    // Nil while the base is unfinished.
    var manifest: Result<Manifest, any Error>?
    var runningClones: [String]

    var isRunning: Bool { listed.map { !$0.status.state.isFinal } ?? false }

    var readableManifest: Manifest? {
        guard case .success(let manifest) = manifest else { return nil }
        return manifest
    }
}

// A listed machine's manifest is read only when it is named like a base of the kind.
struct BaseLibrary<Manifest: IntegrationBaseManifest> {
    typealias Base = LibraryBase<Manifest>

    static var folder: URL { IntegrationTests.CloudImages.library }

    var listing: LibraryListing
    var bases: [Base]
    var machines: [IntegrationBase.LibraryMachine]

    static func read(_ environment: IntegrationEnvironment) throws -> BaseLibrary {
        let kind = Manifest.kind
        let listing = try environment.listing()
        var bases: [Base] = []
        var machines: [IntegrationBase.LibraryMachine] = []
        for listed in listing.machines {
            let bundle = MachineBundle(library: folder, id: listed.id)
            var machine = IntegrationBase.LibraryMachine(listed, hasManifest: false)
            guard machine.isBaseLike(kind) else {
                machines.append(machine)
                continue
            }
            let manifest = Self.manifest(in: bundle)
            machine.hasManifest = manifest != nil
            machines.append(machine)
            let clones = listing.machines.filter {
                $0.configuration?.origin?.machine == listed.id && !$0.status.state.isFinal
            }
            bases.append(
                Base(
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
                IntegrationBase.isBaseName(manifest.name, kind: kind)
            else { continue }
            bases.append(
                Base(name: manifest.name, bundle: bundle, listed: nil, manifest: .success(manifest), runningClones: []))
        }
        return BaseLibrary(listing: listing, bases: bases, machines: machines)
    }

    func base(named name: String) -> Base? {
        bases.first { $0.name == name }
    }

    func base(withID id: VirtualMachineID) -> Base? {
        bases.first { $0.listed?.id == id }
    }

    // A bundle the tree cannot list has none it can read.
    func snapshots(of base: Base, in environment: IntegrationEnvironment) throws -> [String] {
        guard base.listed != nil else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            [SnapshotDetails].self,
            from: Data(environment.run(environment.cli, "snapshot", "list", base.name, "--json").utf8)
        ).map(\.record.name)
    }

    // Unlisted bundles go with FileManager, since osmatesd cannot read them.
    func retain(_ current: String, in environment: IntegrationEnvironment) {
        let kind = Manifest.kind
        let retention = IntegrationBase.retention(of: machines, current: current, kind: kind)
        for name in retention.withoutManifest {
            print("\(kind.title): not deleted: \(name) has no manifest; delete it by hand if a \(kind.target) left it.")
        }
        for name in retention.deleted {
            print("\(kind.title): deleting \(name), which is not the base this tree uses.")
            environment.delete(name)
        }
        for base in bases where base.listed == nil {
            let path = base.bundle.url.path
            print("\(kind.title): removing the bundle of \(base.name), which this tree cannot list: \(path)")
            try? FileManager.default.removeItem(at: base.bundle.url)
        }
    }

    static func manifest(in bundle: MachineBundle) -> Result<Manifest, any Error>? {
        let url = bundle.url.appending(path: IntegrationBase.fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return Result { try Manifest.decode(data) }
    }

    static func write(_ manifest: Manifest, to bundle: MachineBundle) throws {
        try manifest.encoded().write(to: bundle.url.appending(path: IntegrationBase.fileName), options: .atomic)
    }

    // What a start writes: a base that keeps them as they were was never started.
    static func stamps(of bundle: MachineBundle) throws -> [String: IntegrationBase.FileStamp] {
        var stamps: [String: IntegrationBase.FileStamp] = [:]
        for file in Manifest.stamped(bundle) {
            stamps[file.lastPathComponent] = try stamp(of: file)
        }
        return stamps
    }

    static func stamp(of file: URL) throws -> IntegrationBase.FileStamp {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return IntegrationBase.FileStamp(
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            modified: attributes[.modificationDate] as? Date ?? .distantPast)
    }

    static func allocatedBytes(of files: [URL]) -> UInt64 {
        files.reduce(0) { total, file in
            let size = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
            return total + UInt64(size ?? 0)
        }
    }

    // ATTR_CMNEXT_PRIVATESIZE leaves out blocks the file shares with a clone or a snapshot (getattrlist(2)).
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

    static func tree() -> String {
        let git = URL(filePath: "/usr/bin/git")
        let repository = IntegrationEnvironment.repository.path
        let head = (try? IntegrationEnvironment.run(git, ["-C", repository, "rev-parse", "--short", "HEAD"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let changes = try? IntegrationEnvironment.run(
            git, ["-C", repository, "status", "--porcelain", "--untracked-files=no"])
        return (head ?? "unknown") + (changes?.isEmpty == false ? "+" : "")
    }
}
