import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// ADR-0176: a clone's bundle has its source's machine identifier only when its origin kept it, and osmatesd reads an
// identifier only as a small regular file.
extension FileMachineStoreTests {
    @Test func aCloneThatKeepsTheIdentifierCopiesIt() async throws {
        let source = configuration()
        let bundle = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
        let identifier = Data((0..<64).map { UInt8($0) })
        try identifier.write(to: bundle.machineIdentifier)
        var kept = configuration(name: "kept")
        kept.origin = MachineOrigin(machine: source.id, name: source.name, keptIdentifier: true)
        var new = configuration(name: "new")
        new.origin = MachineOrigin(machine: source.id, name: source.name)

        let keptBundle = try await store.clone(kept, from: source.id, files: nil, seed: nil)
        let newBundle = try await store.clone(new, from: source.id, files: nil, seed: nil)

        #expect(try Data(contentsOf: keptBundle.machineIdentifier) == identifier)
        #expect(store.machineIdentifier(of: kept.id) == identifier)
        #expect(!FileManager.default.fileExists(atPath: newBundle.machineIdentifier.path))
        #expect(store.machineIdentifier(of: new.id) == nil)
    }

    @Test func aCloneThatKeepsAMissingIdentifierIsNotMade() async throws {
        let source = configuration()
        _ = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
        var kept = configuration(name: "kept")
        kept.origin = MachineOrigin(machine: source.id, name: source.name, keptIdentifier: true)

        await #expect(throws: StorageError.self) {
            _ = try await store.clone(kept, from: source.id, files: nil, seed: nil)
        }

        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: kept.id).url.path))
    }

    @Test func theIdentifierIsASmallRegularFile() async throws {
        let machine = configuration()
        let bundle = try await store.create(machine, rootDiskFrom: baseImage, seed: seed)
        #expect(store.machineIdentifier(of: machine.id) == nil, "none before a first start")

        try Data().write(to: bundle.machineIdentifier)
        #expect(store.machineIdentifier(of: machine.id) == nil, "an empty file")
        try Data(count: FileMachineStore.largestIdentifier + 1).write(to: bundle.machineIdentifier)
        #expect(store.machineIdentifier(of: machine.id) == nil, "a file past 4 KiB")
        try FileManager.default.removeItem(at: bundle.machineIdentifier)
        let elsewhere = root.appending(path: "identifier.bin")
        try Data([1, 2, 3]).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: bundle.machineIdentifier, withDestinationURL: elsewhere)
        #expect(store.machineIdentifier(of: machine.id) == nil, "a link")
        try FileManager.default.removeItem(at: bundle.machineIdentifier)
        try FileManager.default.createDirectory(at: bundle.machineIdentifier, withIntermediateDirectories: false)
        #expect(store.machineIdentifier(of: machine.id) == nil, "a folder")
        try FileManager.default.removeItem(at: bundle.machineIdentifier)

        let identifier = Data(count: FileMachineStore.largestIdentifier)
        try identifier.write(to: bundle.machineIdentifier)
        #expect(store.machineIdentifier(of: machine.id) == identifier)
    }
}
