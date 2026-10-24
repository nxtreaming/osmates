import Darwin
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesFUSE

// The guest's session in a server of a restored machine, which its driver goes on with by the numbers it holds
// (ADR-0064).
extension FUSEServerTests {
    // A server as the restored machine's worker opens it: the same shares, then the saved session.
    func restoredServer() throws -> (FUSEServer, FUSEClient) {
        let session = try server.saveSession()
        let restored = FUSEServer()
        _ = restored.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        try restored.restoreSession(session)
        return (restored, FUSEClient(restored))
    }

    @Test func restoresTheGuestsNodesAndOpenFiles() throws {
        try folder.write("before", to: "notes/a.txt")
        let directory = try #require(client.node("work/notes"))
        let file = try #require(client.lookup(directory, "a.txt")).node
        let handle = try #require(client.open(file, flags: Self.readOnly)).u64(at: 0)
        let listing = try #require(client.opendir(directory)).u64(at: 0)
        let (_, restored) = try restoredServer()
        #expect(text(restored.read(handle, size: 64)) == "before", "the open file reads as before")
        #expect(restored.getattr(file)?.error == 0)
        #expect(restored.lookup(directory, "a.txt")?.node == file, "the same node for the same file")
        let entries = restored.readdir(listing, plus: false).map { FUSEClient.entries(of: $0.payload, plus: false) }
        #expect(entries?.map(\.name).contains("a.txt") == true)
        #expect(restored.lookup(1, "work")?.node == (try share()), "the share's folder keeps its node")
        #expect(restored.initialize()?.error == 0)
    }

    @Test func answersNoEntryForAFileReplacedSinceTheSave() throws {
        let original = try folder.write("before", to: "a.txt")
        let file = try #require(client.node("work/a.txt"))
        let handle = try #require(client.open(file, flags: Self.readOnly)).u64(at: 0)
        let session = try server.saveSession()
        try FileManager.default.removeItem(at: original)
        try folder.write("another file", to: "a.txt")
        let restored = FUSEServer()
        _ = restored.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        try restored.restoreSession(session)
        let client = FUSEClient(restored)
        #expect(client.getattr(file)?.error == LinuxErrno.noEntry)
        #expect(client.read(handle, size: 64)?.error == LinuxErrno.noEntry)
        #expect(client.lookup(try share(), "a.txt")?.node != file, "the new file is a new node")
    }

    @Test func dropsTheNodesOfAShareGoneSinceTheSave() throws {
        try folder.write("before", to: "a.txt")
        let file = try #require(client.node("work/a.txt"))
        let session = try server.saveSession()
        let other = try TemporaryFolder()
        let restored = FUSEServer()
        _ = restored.setShares([SharedFolder(name: "docs", folder: other.url)], outside: [])
        try restored.restoreSession(session)
        let client = FUSEClient(restored)
        #expect(client.getattr(file)?.error == LinuxErrno.noEntry)
        #expect(client.list(1)?.map(\.name) == ["docs"])
        #expect(client.lookup(1, "docs")?.error == 0)
    }

    @Test func refusesASessionForAServerThatHasOne() throws {
        let session = try server.saveSession()
        #expect(throws: FUSEServer.SessionError.self) { try server.restoreSession(session) }
        #expect(throws: FUSEServer.SessionError.self) { try FUSEServer().restoreSession(Data("not one".utf8)) }
    }
}
