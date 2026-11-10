import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesPlatform

// A share's folder read through no link: a link is listed with its target and never followed, also one on the way to
// a file, and a FIFO in a file's place does not hold the read (ADR-0168).
@Suite(.timeLimit(.minutes(1))) struct HostShareFilesTests {
    let files = HostShareFiles()

    func share() throws -> URL {
        let root = try HostFilesTests.temporaryRoot()
        try FileManager.default.createDirectory(
            at: root.appending(path: ".git/hooks"), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: root.appending(path: ".git/hooks/pre-commit"))
        chmod(root.appending(path: ".git/hooks/pre-commit").path, 0o755)
        try Data("[core]\n".utf8).write(to: root.appending(path: ".git/config"))
        return root
    }

    @Test func listsItemsAsLstatSeesThem() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try HostFilesTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: ".vscode").path, withDestinationPath: outside.path)
        mkfifo(root.appending(path: "pipe").path, 0o644)

        let top = try files.entries(of: [], in: root.path, limit: 100)
        let byName = Dictionary(uniqueKeysWithValues: top.entries.map { ($0.name, $0) })
        #expect(Set(byName.keys) == [".git", ".vscode", "pipe"] && !top.isCut)
        #expect(byName[".git"]?.kind == .folder)
        #expect(byName[".vscode"]?.kind == .link && byName[".vscode"]?.target == outside.path)
        #expect(byName["pipe"]?.kind == .other)
        let hooks = try files.entries(of: [".git", "hooks"], in: root.path, limit: 100)
        #expect(hooks.entries.map(\.name) == ["pre-commit"] && hooks.entries.first?.executable == true)
        #expect(try files.entries(of: [], in: root.path, limit: 2).isCut)
    }

    @Test func hashesAndReadsAFileWithinItsLimit() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        let digest = SHA256.hash(data: Data("#!/bin/sh\n".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(try files.sha256(of: [".git", "hooks", "pre-commit"], in: root.path, limit: 100) == digest)
        #expect(try files.sha256(of: [".git", "hooks", "pre-commit"], in: root.path, limit: 3) == nil)
        #expect(try files.read([".git", "config"], in: root.path, limit: 100) == Array("[core]\n".utf8))
        #expect(try files.read([".git", "config"], in: root.path, limit: 2) == nil)
    }

    // A link on the way, also where a folder was, fails; the share's own folder may be one, as the person chose it.
    @Test func followsNoLinkBelowTheSharesFolder() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try HostFilesTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside.appending(path: "hooks"), withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appending(path: "hooks/pre-commit"))
        try FileManager.default.removeItem(at: root.appending(path: ".git/hooks"))
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: ".git/hooks").path, withDestinationPath: outside.appending(path: "hooks").path)
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "Makefile").path,
            withDestinationPath: outside.appending(path: "hooks/pre-commit").path)

        #expect(throws: HostFileError.self) { try files.entries(of: [".git", "hooks"], in: root.path, limit: 10) }
        #expect(throws: HostFileError.self) {
            try files.sha256(of: [".git", "hooks", "pre-commit"], in: root.path, limit: 100)
        }
        #expect(throws: HostFileError.self) { try files.read(["Makefile"], in: root.path, limit: 100) }

        let linked = try HostFilesTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: linked) }
        try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: root.path)
        #expect(try files.entries(of: [".git"], in: linked.path, limit: 10).entries.count == 2)
    }

    @Test func aFIFOInAFilesPlaceDoesNotHoldTheRead() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        mkfifo(root.appending(path: "Makefile").path, 0o644)
        #expect(throws: HostFileError.self) { try files.sha256(of: ["Makefile"], in: root.path, limit: 100) }
    }
}
