import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// In a home and folders of the test's own (ADR-0127 points 1, 3 and 5).
@Suite final class CommandLineLinkerTests {
    final class Reads: Sendable {
        let paths = Mutex<[String]>([])
    }

    let root: URL
    let home: URL
    let app: URL
    let other: URL
    let homebrew: URL
    let caskroom: URL
    let system: URL
    let builds = Reads()
    var linker: CommandLineLinker { linker() }

    func linker(caskroom: URL? = nil, systemFolder: URL? = nil) -> CommandLineLinker {
        let builds = builds
        return CommandLineLinker(
            home: home, homebrewFolder: homebrew, caskroom: caskroom, systemFolder: systemFolder,
            buildOfApp: { app in
                builds.paths.withLock { $0.append(DisplayPath.bare(app)) }
                return FileManager.default.fileExists(atPath: app.path(percentEncoded: false))
                    ? AppBuild(version: "0.3.0", signature: "aa") : nil
            })
    }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-cli-\(UUID().uuidString)", directoryHint: .isDirectory
        ).resolvingSymlinksInPath()
        home = root.appending(path: "home", directoryHint: .isDirectory)
        app = root.appending(path: "Applications/OSMates.app", directoryHint: .isDirectory)
        other = root.appending(path: "Downloads/OSMates.app", directoryHint: .isDirectory)
        homebrew = root.appending(path: "homebrew/bin", directoryHint: .isDirectory)
        caskroom = root.appending(path: "homebrew/Caskroom/osmates", directoryHint: .isDirectory)
        system = root.appending(path: "usr/local/bin", directoryHint: .isDirectory)
        for bundle in [app, other] {
            let helpers = bundle.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: helpers.appending(path: "osmates"))
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homebrew, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var link: URL { home.appending(path: ".local/bin/osmates") }

    func target(of url: URL) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false))
    }

    func command(of bundle: URL) -> String {
        bundle.appending(path: "Contents/Helpers/osmates").path(percentEncoded: false)
    }

    func mode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int
    }

    func makeLink(to target: String, at url: URL? = nil) throws {
        let url = url ?? link
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: url.path(percentEncoded: false), withDestinationPath: target)
    }

    @Test func makesTheFoldersAndTheLink() throws {
        try linker.link(to: app)

        #expect(try mode(of: home.appending(path: ".local")) == 0o755)
        #expect(try mode(of: home.appending(path: ".local/bin")) == 0o755)
        let target = try target(of: link)
        #expect(target == command(of: app))
        #expect(target.hasPrefix("/"))
        #expect(linker.scan().personal == .link(to: command(of: app)))
    }

    @Test func replacesALinkToAnotherCopy() throws {
        try makeLink(to: command(of: other))

        try linker.link(to: app)

        #expect(try target(of: link) == command(of: app))
        let left = try FileManager.default.contentsOfDirectory(atPath: linker.folder.path(percentEncoded: false))
        #expect(left == ["osmates"], "the temporary link was renamed over it")
    }

    final class Reader: Sendable {
        let stop = Mutex(false)
        let reads = Mutex(0)
        let misses = Mutex(0)
        let started = FakeSignal()
    }

    @Test(.timeLimit(.minutes(1))) func aReplacedLinkIsNeverMissing() async throws {
        try makeLink(to: command(of: other))
        let path = link.path(percentEncoded: false)
        let reader = Reader()
        // The reader spins on a thread of its own, against links replaced as fast as the test can.
        let reading = TestThread {
            var status = stat()
            while !reader.stop.withLock({ $0 }) {
                let found = lstat(path, &status) == 0
                let reads = reader.reads.withLock { reads in
                    reads += 1
                    return reads
                }
                if !found { reader.misses.withLock { $0 += 1 } }
                if reads == 1 { reader.started.changed() }
            }
        }
        defer { reader.stop.withLock { $0 = true } }
        #expect(await reader.started.wait(after: 0, upTo: .seconds(10)), "the reader started")

        for turn in 0..<500 {
            try linker.link(to: turn.isMultiple(of: 2) ? app : other)
        }
        reader.stop.withLock { $0 = true }
        #expect(try await reading.value() != nil, "the reader stopped")

        #expect(reader.misses.withLock { $0 } == 0, "of \(reader.reads.withLock { $0 }) reads")
        #expect(try target(of: link) == command(of: other))
    }

    @Test func readsHomebrewsAndTheGuidesLinks() throws {
        let brewed = homebrew.appending(path: "osmates")
        let byHand = system.appending(path: "osmates")
        try makeLink(to: command(of: app), at: brewed)
        try makeLink(to: command(of: other), at: byHand)
        let linker = linker(caskroom: caskroom, systemFolder: system)

        #expect(!linker.scan().hasCaskroom)
        try FileManager.default.createDirectory(at: caskroom, withIntermediateDirectories: true)
        let scan = linker.scan()

        #expect(scan.hasCaskroom)
        #expect(scan.homebrew == CommandLineLink(path: brewed.path(percentEncoded: false), target: command(of: app)))
        #expect(scan.byHand == CommandLineLink(path: byHand.path(percentEncoded: false), target: command(of: other)))
        #expect(scan.personal == .nothing)
    }

    @Test func refusesAFileItDidNotMake() throws {
        try FileManager.default.createDirectory(at: linker.folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: link)

        #expect(throws: ClientError.notOurs(linker.personalLink)) { try self.linker.link(to: self.app) }
        #expect(throws: ClientError.notOurs(linker.personalLink)) { try self.linker.unlink() }
        #expect(try String(contentsOf: link, encoding: .utf8) == "mine")
        #expect(linker.scan().personal == .other)
    }

    @Test func unlinkRemovesOnlyAnOSMatesCommand() throws {
        try makeLink(to: "/usr/bin/true")
        #expect(throws: ClientError.notOurs(linker.personalLink)) { try self.linker.unlink() }
        #expect(try target(of: link) == "/usr/bin/true")

        try FileManager.default.removeItem(at: link)
        try linker.link(to: app)
        try linker.unlink()
        #expect(linker.scan().personal == .nothing)
        try linker.unlink()
    }

    @Test func repairsAPersonalLinkWhoseAppIsGone() throws {
        try makeLink(to: root.appending(path: "Gone/OSMates.app/Contents/Helpers/osmates").path(percentEncoded: false))

        #expect(try linker.repairIfGone(app: app))

        #expect(try target(of: link) == command(of: app))
        #expect(try !linker.repairIfGone(app: other), "a link that resolves stays")
    }

    @Test func leavesALinkToAnotherCopyThatExists() throws {
        try makeLink(to: command(of: other))

        #expect(try !linker.repairIfGone(app: app))

        #expect(try target(of: link) == command(of: other))
    }

    @Test func leavesLinksInOtherFolders() throws {
        let gone = root.appending(path: "Gone/OSMates.app/Contents/Helpers/osmates").path(percentEncoded: false)
        let brewed = homebrew.appending(path: "osmates")
        try makeLink(to: gone, at: brewed)

        #expect(try !linker.repairIfGone(app: app))

        #expect(try target(of: brewed) == gone)
        #expect(linker.scan().personal == .nothing)
        #expect(linker.scan().homebrew?.target == gone)
        #expect(!FileManager.default.fileExists(atPath: linker.folder.path(percentEncoded: false)))
    }

    @Test func scansWithoutFollowing() throws {
        let chain = root.appending(path: "chain")
        try makeLink(to: command(of: app), at: chain)
        try makeLink(to: "../../../chain")

        #expect(linker.scan().personal == .link(to: chain.path(percentEncoded: false)))

        try FileManager.default.removeItem(at: link)
        let missing = root.appending(path: "missing").path(percentEncoded: false)
        try makeLink(to: missing)
        #expect(linker.scan().personal == .link(to: missing), "a link to nothing is still a link")
    }

    @Test func readsAnotherCopysVersionThroughTheClosure() throws {
        try makeLink(to: command(of: other))

        let scan = linker.scan()

        #expect(scan.personalBuild == AppBuild(version: "0.3.0", signature: "aa"))
        #expect(builds.paths.withLock { $0 } == [DisplayPath.bare(other)])
        try FileManager.default.removeItem(at: other)
        #expect(linker.scan().personalBuild == nil, "a copy that is gone has no version")
    }

    @Test func otherCommandsSkipDotNamesAndOsmates() throws {
        try FileManager.default.createDirectory(at: linker.folder, withIntermediateDirectories: true)
        for name in ["uv", "claude", ".hidden"] {
            try Data().write(to: linker.folder.appending(path: name))
        }
        try linker.link(to: app)

        #expect(linker.otherCommands() == ["claude", "uv"])
        #expect(linker.scan().otherCommands == ["claude", "uv"])
    }
}
