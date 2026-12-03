import Foundation
import OSMatesDomain
import Testing
import Virtualization

@testable import OSMatesVirtualization

// ADR-0167 point 5: a cold start makes a Linux machine's variable store match its setting through the framework's
// calls, which need no entitlement. Behavior only: the keys Apple's enrollment writes are checked on the Mac by
// IntegrationTests.SecureBootStore, so that a macOS update fails that suite and not every pull request. One store at a
// time, as a worker has it. The calls are macOS 27's (ADR-0221).
@Suite(.serialized, .timeLimit(.minutes(1))) struct SecureBootStoreTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-secure-boot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var store: URL { folder.appending(path: "nvram.bin") }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    func modified() throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: store.path)[.modificationDate] as? Date
    }

    @available(macOS 27.0, *)
    @Test func onEnrollsTheDefaultsOnceAndTurnsItOn() throws {
        defer { remove() }
        try SecureBootStore.apply(true, at: store, macOS: .everyFeature)
        let variables = VZEFIVariableStore(url: store)
        #expect(try variables.isSecureBootEnabled)
        let db = try variables.enrolledSecureBootSignatures.dbSignatures.flatMap(\.signatures)
        #expect(!db.isEmpty)

        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: store.path)
        try SecureBootStore.apply(true, at: store, macOS: .everyFeature)
        #expect(try modified() == Date(timeIntervalSince1970: 1), "a store that matches is not written")
        #expect(try variables.enrolledSecureBootSignatures.dbSignatures.flatMap(\.signatures).count == db.count)
    }

    @available(macOS 27.0, *)
    @Test func offKeepsTheKeysAndOnAgainTurnsItBackOn() throws {
        defer { remove() }
        try SecureBootStore.apply(true, at: store, macOS: .everyFeature)
        let before = try VZEFIVariableStore(url: store).enrolledSecureBootSignatures
        try SecureBootStore.apply(false, at: store, macOS: .everyFeature)
        let variables = VZEFIVariableStore(url: store)
        #expect(try !variables.isSecureBootEnabled)
        let after = try variables.enrolledSecureBootSignatures
        #expect(after.keyExchangeKeys.flatMap(\.signatures).count == before.keyExchangeKeys.flatMap(\.signatures).count)
        #expect(after.dbSignatures.flatMap(\.signatures).count == before.dbSignatures.flatMap(\.signatures).count)
        #expect(after.dbxSignatures.flatMap(\.signatures).count == before.dbxSignatures.flatMap(\.signatures).count)
        try SecureBootStore.apply(true, at: store, macOS: .everyFeature)
        #expect(try VZEFIVariableStore(url: store).isSecureBootEnabled)
    }

    @available(macOS 27.0, *)
    @Test func offMakesNoStore() throws {
        defer { remove() }
        try SecureBootStore.apply(false, at: store, macOS: .everyFeature)
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }

    // Once a damaged store is read, every later store call of the framework in that process fails, so the read runs
    // in a process of its own.
    @available(macOS 27.0, *)
    @Test func offOnADamagedStoreStartsAnyway() async throws {
        defer { remove() }
        try SecureBootStore.apply(true, at: store, macOS: .everyFeature)
        let whole = try Data(contentsOf: store)
        try whole.prefix(whole.count / 2).write(to: store)
        await #expect(processExitsWith: .success) { [path = store.path as String] in
            do {
                try SecureBootStore.apply(false, at: URL(filePath: path), macOS: .everyFeature)
            } catch {
                exit(EXIT_FAILURE)
            }
        }
    }

    @available(macOS 27.0, *)
    @Test func onThatCannotWriteFailsTheStart() throws {
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            remove()
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        #expect {
            try SecureBootStore.apply(true, at: store, macOS: .everyFeature)
        } throws: { error in
            guard case VirtualizationError.secureBootUnavailable(let path, _) = error else { return false }
            return path == store.path
        }
    }
}

// ADR-0221: a Mac older than macOS 27 has no Secure Boot calls; on fails the start before the store is touched, and off
// leaves the store as the firmware has it.
@Suite(.timeLimit(.minutes(1))) struct SecureBootStoreBeforeMacOS27Tests {
    @Test func onFailsTheStartAndOffWritesNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-secure-boot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = folder.appending(path: "nvram.bin")

        #expect {
            try SecureBootStore.apply(true, at: store, macOS: .floor)
        } throws: { error in
            guard case VirtualizationError.secureBootNeedsMacOS = error else { return false }
            return String(describing: error)
                == "This Mac doesn't offer Secure Boot on Apple Virtualization, which needs macOS 27 or later. "
                + "Turn it off in the machine's settings to start it."
        }
        try SecureBootStore.apply(false, at: store, macOS: .floor)
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }
}
