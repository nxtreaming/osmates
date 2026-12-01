import Foundation
import Testing

@testable import OSMatesDomain

// The shares' paths at the mount point of a Linux or macOS guest (ADR-0082); the Windows drive's are in
// SharedFolderTests.
@Suite struct SharePathsTests {
    static let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))
    static let docs = SharedFolder(name: "Tài liệu", folder: URL(filePath: "/Volumes/Data/docs"), readOnly: true)

    @Test(arguments: [SharePaths.linuxRoot, SharePaths.macOSRoot])
    func mapsTheMacToTheMountPointAndBack(root: String) {
        let paths = SharePaths(shares: [Self.work, Self.docs], guestRoot: root)
        #expect(paths.guestPath(of: "/Users/me/work/src/a.c")?.path == "\(root)/work/src/a.c")
        #expect(paths.guestPath(of: "/Users/me/work")?.path == "\(root)/work")
        #expect(paths.guestPath(of: "/volumes/data/DOCS/b:c?.txt")?.path == "\(root)/Tài liệu/b:c?.txt")
        #expect(paths.guestPath(of: "/Users/me/workshop/a") == nil)
        #expect(paths.macPath(of: "\(root)/work/src/a.c")?.path == "/Users/me/work/src/a.c")
        #expect(paths.macPath(of: "\(root)/Tài liệu/x")?.share == Self.docs)
        #expect(paths.macPath(of: "\(root)/work")?.path == "/Users/me/work")
    }

    // The guest is untrusted.
    @Test(arguments: [SharePaths.linuxRoot, SharePaths.macOSRoot])
    func refusesGuestPathsThatLeaveTheShares(root: String) {
        let paths = SharePaths(shares: [Self.work], guestRoot: root)
        for path in [
            "\(root)/work/../../etc/passwd", "\(root)/work/./a", "\(root)/work//a", "\(root)/other/a", "\(root)",
            "\(root)/", "\(root)/work/a\u{0}b", "/etc/passwd", "\(root)x/work/a",
        ] {
            #expect(paths.macPath(of: path) == nil, "\(path)")
        }
    }

    @Test func knowsAShareFolderFromWhatItHolds() {
        let paths = SharePaths(shares: [Self.work, Self.docs], guestRoot: SharePaths.linuxRoot)
        #expect(paths.isShareFolder("/Users/me/work") && paths.isShareFolder("/volumes/data/DOCS"))
        for path in ["/Users/me/work/src", "/Users/me", "/Users/me/workshop", "/", "work", "/Users/me/work/"] {
            #expect(!paths.isShareFolder(path), "\(path)")
        }
    }

    @Test func takesOnlyTheMountPointsAndDriveRoots() {
        #expect(SharePaths.isRoot("/mnt/osmates") && SharePaths.isRoot("/Volumes/osmates") && SharePaths.isRoot("Z:\\"))
        for root in ["/mnt", "/mnt/osmates/", "/tmp", "Z:", "/Volumes/My Shared Files"] {
            #expect(!SharePaths.isRoot(root), "\(root)")
        }
        #expect(SharePaths.mountPoint(for: .linux) == "/mnt/osmates")
        #expect(SharePaths.mountPoint(for: .macOS) == "/Volumes/osmates")
        #expect(SharePaths.mountPoint(for: .windows) == nil)
    }
}

// What the agent mounts the shares again for (ADR-0082).
@Suite struct ShareGenerationTests {
    static let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))
    static let docs = SharedFolder(name: "docs", folder: URL(filePath: "/Users/me/docs"))

    @Test func changesWithAFolderOrReadOnlyUnderTheSameName() {
        let base = ShareGeneration.of([Self.work, Self.docs])
        #expect(ShareGeneration.of([Self.docs, Self.work]) == base, "the order does not count")
        #expect(
            ShareGeneration.of([SharedFolder(name: "work", folder: URL(filePath: "/Users/me/other")), Self.docs])
                != base)
        #expect(
            ShareGeneration.of([
                SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"), readOnly: true), Self.docs,
            ]) != base)
        #expect(ShareGeneration.of([Self.work]) != base)
        #expect(ShareGeneration.of([]) != base)
        #expect(
            ShareGeneration.of([
                SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"), events: false), Self.docs,
            ]) == base, "events change no mount")
        #expect(base.count == 16 && base.allSatisfy(\.isHexDigit))
    }
}
