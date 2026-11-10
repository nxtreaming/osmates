import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// firmware.fd is swapped alone in one step and goes with every snapshot, which its revert and a clone of it take back;
// nvram.bin and the TPM state stay as they are (ADR-0172).
extension FileMachineStoreTests {
    func code(_ text: String, mode: Int = 0o444) throws -> URL {
        let file = root.appending(path: "code-\(text).fd")
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        return file
    }

    func machineWithFirmware(_ text: String = "old code") async throws -> (MachineConfiguration, MachineBundle) {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try Data(text.utf8).write(to: bundle.firmwareCode)
        try Data("nvram".utf8).write(to: bundle.variableStore)
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try Data("sealed".utf8).write(to: bundle.tpmState.appending(path: "permanent"))
        return (configuration, bundle)
    }

    @Test func replacesTheFirmwareAlone() async throws {
        let (configuration, bundle) = try await machineWithFirmware()
        let new = try code("new code")

        try await store.replaceFirmware(of: configuration.id, with: new)

        #expect(try Data(contentsOf: bundle.firmwareCode) == Data("new code".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: bundle.firmwareCode.path)[.posixPermissions]
        #expect(mode as? Int == 0o444, "the cache's mode stays")
        #expect(try Data(contentsOf: bundle.variableStore) == Data("nvram".utf8))
        #expect(try Data(contentsOf: bundle.tpmState.appending(path: "permanent")) == Data("sealed".utf8))
        let left = try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)
        #expect(!left.contains { $0.hasSuffix(".incoming") }, "\(left)")
    }

    @Test func readsAFirmwareFilesSizeAndDigest() async throws {
        let file = try code("some code")

        let read = try await store.firmwareFile(file)

        #expect(read.size == 9)
        #expect(read.sha256 == SHA256.hash(data: Data("some code".utf8)).map { String(format: "%02x", $0) }.joined())
        await #expect(throws: StorageError.self) {
            try await store.firmwareFile(root.appending(path: "missing.fd"))
        }
    }

    @Test func aSnapshotHoldsTheFirmwareAndARevertBringsItBack() async throws {
        let (configuration, bundle) = try await machineWithFirmware()
        let record = SnapshotRecord(name: "before", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        #expect(await store.snapshotHoldsFirmware(record.id, of: configuration.id))
        #expect(try Data(contentsOf: bundle.snapshot(record.id).firmwareCode) == Data("old code".utf8))

        try await store.replaceFirmware(of: configuration.id, with: try code("new code"))
        try await store.revert(configuration.id, to: record.id)

        #expect(try Data(contentsOf: bundle.firmwareCode) == Data("old code".utf8))
    }

    // A running machine's worker stages its snapshot; the firmware joins it when osmatesd commits it.
    @Test func aSnapshotAWorkerStagedHoldsTheFirmwareToo() async throws {
        let (configuration, bundle) = try await machineWithFirmware()
        let record = SnapshotRecord(name: "running", includesMemory: false, hardware: .test)
        let staged = bundle.stagedSnapshot(record.id)
        try FileManager.default.createDirectory(at: staged.url, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundle.rootDisk, to: staged.rootDisk)

        try await store.commitSnapshot(record, screen: nil, of: configuration.id)

        #expect(try Data(contentsOf: bundle.snapshot(record.id).firmwareCode) == Data("old code".utf8))
    }

    @Test func aRevertToASnapshotWithoutFirmwareKeepsTheMachines() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = SnapshotRecord(name: "linux", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        #expect(!(await store.snapshotHoldsFirmware(record.id, of: configuration.id)))
        try Data("later code".utf8).write(to: bundle.firmwareCode)

        try await store.revert(configuration.id, to: record.id)

        #expect(try Data(contentsOf: bundle.firmwareCode) == Data("later code".utf8))
    }

    @Test func aCloneOfASnapshotTakesItsFirmware() async throws {
        let (source, bundle) = try await machineWithFirmware()
        let record = SnapshotRecord(name: "before", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: source.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: source.id)
        try await store.replaceFirmware(of: source.id, with: try code("new code"))

        let early = try await store.clone(
            configuration(name: "early"), from: source.id, files: bundle.snapshot(record.id), seed: nil)
        let now = try await store.clone(configuration(name: "now"), from: source.id, files: nil, seed: nil)

        #expect(try Data(contentsOf: early.firmwareCode) == Data("old code".utf8))
        #expect(try Data(contentsOf: now.firmwareCode) == Data("new code".utf8))
    }

    @Test func readsTheVariableStoresLayoutFromItsHead() async throws {
        let (_, bundle) = try await machineWithFirmware()
        await #expect(throws: StorageError.self) { try await store.variableStoreLayout(of: bundle.variableStore) }
    }
}
