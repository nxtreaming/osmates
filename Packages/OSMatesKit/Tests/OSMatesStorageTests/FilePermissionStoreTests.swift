import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesStorage

@Suite struct FilePermissionStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-permissions-\(UUID().uuidString)")
    var store: FilePermissionStore { FilePermissionStore(file: folder.appending(path: "OSMates/Permissions.json")) }

    let client = AgentClient(
        key: "identifier \"com.anthropic.claude-code\"", kind: .team, name: "claude-code", organization: "Anthropic PBC"
    )

    func book(sessionGrant: Bool = false) -> PermissionBook {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var book = PermissionBook()
        book.saw(client, at: now)
        book.grants.append(
            PermissionGrant(
                clientKey: client.key, target: .machine(VirtualMachineID()), scopes: [.observe, .input],
                folders: [FolderAllowance(path: "/Users/dat/Downloads")], grantedAt: now,
                expiresAt: now.addingTimeInterval(86_400)))
        if sessionGrant {
            book.grants.append(
                PermissionGrant(
                    clientKey: client.key, target: .newMachines, scopes: [.lifecycle], grantedAt: now,
                    session: .process(MachineOwner(processIdentifier: 5, startedAt: now))))
        }
        return book
    }

    // The person's bound on every session of a client (ADR-0143).
    @Test func keepsAClientsProfile() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var saved = book()
        saved.setProfile(.operator, of: client, at: Date(timeIntervalSince1970: 2_000_000_100))
        try store.save(saved)

        let loaded = try store.load()

        #expect(loaded.profile(of: client.key) == .operator)
        #expect(book().profile(of: client.key) == nil, "none until the person sets one")
    }

    @Test func roundTrips() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = book()
        try store.save(saved)
        #expect(try store.load() == saved)
    }

    @Test func writesAtomically() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.save(book())
        try store.save(PermissionBook())
        let files = try FileManager.default.contentsOfDirectory(atPath: store.file.deletingLastPathComponent().path)
        #expect(files == ["Permissions.json"])
        #expect(try store.load() == PermissionBook())
    }

    @Test func refusesAnotherVersion() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(
            at: store.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version": 2, "clients": [], "grants": []}"#.utf8).write(to: store.file)
        #expect(throws: AgentAccessError.unreadableBook("version 2")) { try store.load() }
    }

    @Test func startsEmpty() throws {
        #expect(try store.load() == PermissionBook())
    }

    @Test func neverWritesSessionGrants() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.save(book(sessionGrant: true))
        let text = try String(contentsOf: store.file, encoding: .utf8)
        #expect(!text.contains("lifecycle"))
        #expect(try store.load().grants.count == 1)
    }
}
