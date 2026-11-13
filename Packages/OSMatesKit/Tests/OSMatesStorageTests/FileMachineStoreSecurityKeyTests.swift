import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// The security key's sealed passkeys: written whole beside the bundle's other files, never in a clone, gone the moment
// the machine is deleted or the key is turned off (ADR-0199).
extension FileMachineStoreTests {
    @Test func keepsTheSealedPasskeysInTheBundle() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let storage = FileSecurityKeyStorage(bundle: bundle)
        #expect(try storage.read() == nil)
        try storage.write(Data("sealed".utf8))
        try storage.write(Data("sealed again".utf8))
        #expect(try storage.read() == Data("sealed again".utf8))
        #expect(try mode(of: bundle.securityKey) == 0o600)
        try Data(count: (4 << 20) + 1).write(to: bundle.securityKey)
        #expect(throws: StorageError.self) { try storage.read() }
    }

    @Test func aCloneGetsNoPasskeys() async throws {
        let source = configuration()
        let original = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
        try FileSecurityKeyStorage(bundle: original).write(Data("sealed".utf8))

        let bundle = try await store.clone(configuration(name: "web"), from: source.id, files: nil, seed: nil)

        #expect(!FileManager.default.fileExists(atPath: bundle.securityKey.path))
    }

    @Test func erasesThePasskeysWhenTheKeyGoesOff() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try await store.removeSecurityKey(of: configuration.id)
        try FileSecurityKeyStorage(bundle: bundle).write(Data("sealed".utf8))
        try await store.removeSecurityKey(of: configuration.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.securityKey.path))
    }

    // The bundle waits in the trash; the passkeys do not wait with it.
    @Test func deletesThePasskeysAtOnce() async throws {
        let (store, gate) = gatedStore()
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try FileSecurityKeyStorage(bundle: bundle).write(Data("sealed".utf8))

        try await store.delete(configuration.id)

        let trashed = try #require(trashed(by: store).first.map { MachineBundle(url: $0) })
        #expect(FileManager.default.fileExists(atPath: trashed.configuration.path), "the bundle waits in the trash")
        #expect(!FileManager.default.fileExists(atPath: trashed.securityKey.path))
        gate.open()
        await store.trash.settle()
    }
}
