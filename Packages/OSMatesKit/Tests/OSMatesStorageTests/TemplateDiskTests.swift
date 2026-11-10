import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Testing

// A template's files never change: its machine is an APFS clone that the engine separates before the guest runs, and
// every write of that run lands in the clone's own files (ADR-0053 point 2, ADR-0161).
@Suite(.timeLimit(.minutes(1))) final class TemplateDiskTests {
    let root: URL
    let store: FileMachineStore
    let library: MachineLibrary

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-template-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = FileMachineStore(
            library: root.appending(path: "Machines", directoryHint: .isDirectory),
            sshConfiguration: root.appending(path: "SSH/config"))
        library = .fake(store: store)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // The length and each data region with its offset, so a sparse disk's holes are never read into memory.
    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let descriptor = handle.fileDescriptor
        let length = lseek(descriptor, 0, SEEK_END)
        var hasher = SHA256()
        withUnsafeBytes(of: Int64(length).littleEndian) { hasher.update(bufferPointer: $0) }
        var offset: off_t = 0
        while offset < length {
            let start = lseek(descriptor, offset, SEEK_DATA)
            guard start >= 0 else { break }
            let hole = lseek(descriptor, start, SEEK_HOLE)
            let end = hole < 0 ? length : min(hole, length)
            withUnsafeBytes(of: Int64(start).littleEndian) { hasher.update(bufferPointer: $0) }
            try handle.seek(toOffset: UInt64(start))
            var remaining = Int(end - start)
            while remaining > 0, let chunk = try handle.read(upToCount: min(remaining, 1 << 20)), !chunk.isEmpty {
                hasher.update(data: chunk)
                remaining -= chunk.count
            }
            offset = end
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Every file of the bundle by its path in it.
    static func digests(of bundle: MachineBundle) throws -> [String: String] {
        let folder = bundle.url.resolvingSymlinksInPath().path(percentEncoded: false)
        var digests: [String: String] = [:]
        let files = FileManager.default.enumerator(at: bundle.url, includingPropertiesForKeys: [.isRegularFileKey])
        while let file = files?.nextObject() as? URL {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let path = file.resolvingSymlinksInPath().path(percentEncoded: false)
            digests["/" + path.dropFirst(folder.count).trimmingPrefix("/")] = try sha256(of: file)
        }
        return digests
    }

    static func write(_ blocks: [UInt64], into file: URL) throws {
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        for offset in blocks {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data((0..<4096).map { _ in UInt8.random(in: 0...255) }))
        }
        try handle.synchronize()
    }

    // What an engine does with the spec of a run, as its fake: the split before the guest runs, then the guest's writes
    // to every writable disk, the firmware's variables and the machine's identifier.
    static func run(_ spec: VirtualMachineSpec) async throws {
        for (image, outcome) in await APFSDiskImageCopier().separateDisks(of: spec) {
            if case .failure(let error) = outcome {
                Issue.record("\(image.lastPathComponent) was not separated: \(error)")
            }
        }
        for disk in spec.disks where !disk.readOnly {
            try write([0, 4096, 512 << 10, (1 << 20) - 4096], into: disk.image)
        }
        if case .uefi(let boot) = spec.boot {
            try write([0], into: boot.variableStore)
        }
        if let identifier = spec.machineIdentifierFile {
            try write([0], into: identifier)
        }
    }

    @Test func aTemplatesFilesStayAsTheyAreWhileItsMachineRuns() async throws {
        let image = root.appending(path: "base.img")
        var bytes = Data(count: 1 << 20)
        for offset in stride(from: 0, to: bytes.count, by: 4096) {
            bytes[offset] = UInt8(truncatingIfNeeded: offset >> 12)
        }
        try bytes.write(to: image)
        let address = try #require(MACAddress("02:05:a7:de:00:02"))
        let configuration = MachineConfiguration(
            name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: .nat(macAddress: address),
            account: GuestAccount(user: "dat"))
        let bundle = try await store.create(
            configuration, rootDiskFrom: image,
            seed: CloudInitSeed(instanceID: "instance-1", hostname: "base", user: "dat", macAddress: address))
        try Self.write([0], into: bundle.variableStore)
        let template = try await library.makeTemplate(configuration)
        let before = try Self.digests(of: bundle)
        #expect(before.keys.contains("/disk.img") && before.keys.contains("/nvram.bin"))

        let machine = try await library.clone(
            template, files: nil, snapshot: nil, as: "web", isEphemeral: false, owner: nil)
        let spec = library.spec(for: machine)
        let own = store.bundle(for: machine.id)
        #expect(spec.disks.allSatisfy { !$0.image.path.hasPrefix(bundle.url.path + "/") }, "\(spec.disks)")
        let machineDisk = try Self.sha256(of: own.rootDisk)
        #expect(machineDisk == before["/disk.img"], "the clone starts as the template is")

        try await Self.run(spec)

        #expect(try Self.digests(of: bundle) == before)
        #expect(try Self.sha256(of: own.rootDisk) != machineDisk)
        #expect(try await library.machine(named: "base").isTemplate)
        #expect(machine.origin?.templateSince == template.templateSince && !machine.isTemplate)
    }
}
