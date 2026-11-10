import Foundation
import OSMatesDomain
import Testing
import Virtualization

@testable import OSMatesVirtualization

// ADR-0167 point 5: a cold start makes a Linux machine's variable store match its setting through the framework's
// calls, which need no entitlement. Behavior only: the keys Apple's enrollment writes are checked on the Mac by
// IntegrationTests.SecureBootStore, so that a macOS update fails that suite and not every pull request. One store at a
// time, as a worker has it.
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

    @Test func onEnrollsTheDefaultsOnceAndTurnsItOn() throws {
        defer { remove() }
        try SecureBootStore.apply(true, at: store)
        let variables = VZEFIVariableStore(url: store)
        #expect(try variables.isSecureBootEnabled)
        let db = try variables.enrolledSecureBootSignatures.dbSignatures.flatMap(\.signatures)
        #expect(!db.isEmpty)

        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: store.path)
        try SecureBootStore.apply(true, at: store)
        #expect(try modified() == Date(timeIntervalSince1970: 1), "a store that matches is not written")
        #expect(try variables.enrolledSecureBootSignatures.dbSignatures.flatMap(\.signatures).count == db.count)
    }

    @Test func offKeepsTheKeysAndOnAgainTurnsItBackOn() throws {
        defer { remove() }
        try SecureBootStore.apply(true, at: store)
        let before = try VZEFIVariableStore(url: store).enrolledSecureBootSignatures
        try SecureBootStore.apply(false, at: store)
        let variables = VZEFIVariableStore(url: store)
        #expect(try !variables.isSecureBootEnabled)
        let after = try variables.enrolledSecureBootSignatures
        #expect(after.keyExchangeKeys.flatMap(\.signatures).count == before.keyExchangeKeys.flatMap(\.signatures).count)
        #expect(after.dbSignatures.flatMap(\.signatures).count == before.dbSignatures.flatMap(\.signatures).count)
        #expect(after.dbxSignatures.flatMap(\.signatures).count == before.dbxSignatures.flatMap(\.signatures).count)
        try SecureBootStore.apply(true, at: store)
        #expect(try VZEFIVariableStore(url: store).isSecureBootEnabled)
    }

    @Test func offMakesNoStore() throws {
        defer { remove() }
        try SecureBootStore.apply(false, at: store)
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }

    // Once a damaged store is read, every later store call of the framework in that process fails, so the read runs
    // in a process of its own.
    @Test func offOnADamagedStoreStartsAnyway() async throws {
        defer { remove() }
        try SecureBootStore.apply(true, at: store)
        let whole = try Data(contentsOf: store)
        try whole.prefix(whole.count / 2).write(to: store)
        await #expect(processExitsWith: .success) { [path = store.path as String] in
            do {
                try SecureBootStore.apply(false, at: URL(filePath: path))
            } catch {
                exit(EXIT_FAILURE)
            }
        }
    }

    @Test func onThatCannotWriteFailsTheStart() throws {
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            remove()
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        #expect {
            try SecureBootStore.apply(true, at: store)
        } throws: { error in
            guard case VirtualizationError.secureBootUnavailable(let path, _) = error else { return false }
            return path == store.path
        }
    }
}
