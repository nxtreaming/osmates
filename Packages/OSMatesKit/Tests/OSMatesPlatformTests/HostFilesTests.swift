import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesPlatform

@Suite(.timeLimit(.minutes(1))) struct HostFilesTests {
    // The temporary folder resolved, as /var is /private/var: HostFiles writes only along paths without a link.
    static func temporaryRoot() throws -> URL {
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw POSIXError(.ENOENT)
        }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved)).appending(path: "osmates-host-files-\(UUID().uuidString)")
    }

    // A folder of a file dragged off a guest's window moves to where the person dropped it, and never over another.
    @Test func movesAFolderToWhereNothingIs() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appending(path: ".x.partial/b"), withIntermediateDirectories: true)
        try Data("c".utf8).write(to: root.appending(path: ".x.partial/b/c.txt"))
        try FileManager.default.createDirectory(at: root.appending(path: "taken"), withIntermediateDirectories: true)
        let files = HostFiles()

        try files.move(root.appending(path: ".x.partial/b").path, to: root.appending(path: "b").path)

        #expect(try Data(contentsOf: root.appending(path: "b/c.txt")) == Data("c".utf8))
        #expect(try files.contents(of: root.appending(path: ".x.partial").path).isEmpty)
        #expect(throws: HostFileError.self) {
            try files.move(root.appending(path: "b").path, to: root.appending(path: "taken").path)
        }
    }

    // /private is a firmlink to /System/Volumes/Data/private, as /Users is: both name one folder on its volume, also
    // below it where nothing exists yet.
    @Test func namesAPathOnItsVolumeThroughFirmlinks() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "a"), withIntermediateDirectories: true)
        let files = HostFiles()
        let folder = root.appending(path: "a").path(percentEncoded: false)
        let onVolume = files.volumePath(folder)
        #expect(onVolume.hasPrefix("/System/Volumes/Data/"), "\(onVolume)")
        #expect(files.volumePath("/System/Volumes/Data" + folder) == onVolume)
        #expect(files.volumePath(folder + "/new/x.txt") == onVolume + "/new/x.txt")
        #expect(files.volumePath("/System/Volumes/Data" + folder + "/new") == onVolume + "/new")
    }

    // A share's path the guest named reaches its file through folders only, and the Mac gets the names its folders hold
    // (ADR-0043).
    @Test func findsPathsThatFoldersLeadTo() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        try manager.createDirectory(at: root.appending(path: "share/folder/inner"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appending(path: "outside"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appending(path: "share/folder/a.txt"))
        try Data("b".utf8).write(to: root.appending(path: "outside/b.txt"))
        try manager.createSymbolicLink(
            atPath: root.appending(path: "share/linked").path, withDestinationPath: root.appending(path: "outside").path
        )
        try manager.createSymbolicLink(
            atPath: root.appending(path: "share/folder/last").path,
            withDestinationPath: root.appending(path: "outside/b.txt").path)
        #expect(mkfifo(root.appending(path: "share/fifo").path, 0o644) == 0)
        let files = HostFiles()
        let share = root.appending(path: "share").path

        #expect(files.plainPath(share + "/folder/a.txt", inside: share) == share + "/folder/a.txt")
        #expect(files.plainPath(share + "/folder/inner", inside: share) == share + "/folder/inner")
        #expect(files.plainPath(share, inside: share) == share)
        #expect(
            files.plainPath(share.uppercased() + "/folder/a.txt", inside: share) == share + "/folder/a.txt",
            "the share's folder in any case")
        // Explorer gives the names of a share's folders in capitals.
        let ignoresCase =
            try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false
        #expect(
            files.plainPath(share + "/FOLDER/A.TXT", inside: share) == (ignoresCase ? share + "/folder/a.txt" : nil),
            "the names the folder holds")
        #expect(files.plainPath(share + "/linked/b.txt", inside: share) == nil, "through a link")
        #expect(files.plainPath(share + "/folder/last", inside: share) == nil, "a link at the end")
        #expect(files.plainPath(share + "/fifo", inside: share) == nil)
        #expect(files.plainPath(share + "/folder/missing.txt", inside: share) == nil)
        #expect(files.plainPath(share + "/folder/a.txt/x", inside: share) == nil, "a file on the way")
        #expect(files.plainPath(root.appending(path: "outside/b.txt").path, inside: share) == nil)
        #expect(files.plainPath(share + "/folder/../../outside/b.txt", inside: share) == nil)
    }

    // MARK: - A workspace's baseline (ADR-0082 point 7)

    @Test func clonesFilesAndLinksAndLeavesOutSpecialFiles() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appending(path: "app")
        try FileManager.default.createDirectory(at: workspace.appending(path: "src"), withIntermediateDirectories: true)
        try Data("int a;\n".utf8).write(to: workspace.appending(path: "src/a.c"))
        try Data("#!/bin/sh\n".utf8).write(to: workspace.appending(path: "run.sh"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: workspace.appending(path: "run.sh").path)
        try FileManager.default.createSymbolicLink(
            atPath: workspace.appending(path: "link").path, withDestinationPath: "src/a.c")
        #expect(mkfifo(workspace.appending(path: "fifo").path, 0o644) == 0)
        try FileManager.default.createDirectory(
            at: workspace.appending(path: ".git"), withIntermediateDirectories: true)
        let files = HostFiles()
        let baseline = root.appending(path: "baseline").path(percentEncoded: false)

        let tree = try files.cloneTree(nil, from: workspace.path(percentEncoded: false), into: baseline)
        #expect(tree.entries.map(\.path) == ["link", "run.sh", "src/a.c"])
        #expect(tree.entries.first { $0.path == "run.sh" }?.executable == true)
        #expect(
            tree.entries.first { $0.path == "link" }.map { ($0.kind, $0.target) } ?? (.file, nil) == (.link, "src/a.c"))
        #expect(Set(tree.leftOut.map(\.path)) == ["fifo", ".git"])
        #expect(try Data(contentsOf: URL(filePath: baseline + "/src/a.c")) == Data("int a;\n".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: baseline + "/link") == "src/a.c")
        let listed = try files.cloneTree(
            ["src/a.c", "missing.txt", "docs/gone/a.md"], from: workspace.path(percentEncoded: false),
            into: baseline + "-listed")
        #expect(
            listed.entries.map(\.path) == ["src/a.c"],
            "a tracked file the person deleted is not copied, nor one in a folder they deleted")
    }

    // A folder put in place of another by a link, on the way to a listed file, takes nothing from outside.
    @Test func refusesAFolderSwappedForALink() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(path: "outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appending(path: "a.c"))
        let workspace = root.appending(path: "app")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: workspace.appending(path: "src").path, withDestinationPath: outside.path)
        let baseline = root.appending(path: "baseline").path(percentEncoded: false)

        #expect(throws: (any Error).self) {
            _ = try HostFiles().cloneTree(["src/a.c"], from: workspace.path(percentEncoded: false), into: baseline)
        }
        #expect(!FileManager.default.fileExists(atPath: baseline + "/src/a.c"))
    }

    @Test func buildsAGitFolderFromItsPlanOnly() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let git = root.appending(path: "app/.git")
        for name in ["HEAD", "objects/ab/cd", "logs/HEAD", "FETCH_HEAD"] {
            try FileManager.default.createDirectory(
                at: git.appending(path: name).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: git.appending(path: name))
        }
        let baseline = root.appending(path: "baseline").path(percentEncoded: false)
        let gitDir = git.path(percentEncoded: false)
        try HostFiles().cloneGitFolder(
            GitFolderPlan(
                items: [
                    GitFolderPlan.Item(gitDir: gitDir, name: "HEAD", destination: ".git/HEAD"),
                    GitFolderPlan.Item(gitDir: gitDir, name: "objects", destination: ".git/objects"),
                    GitFolderPlan.Item(gitDir: gitDir, name: "objects/ab", destination: ".git/modules/m/objects/ab"),
                ],
                folders: [".git/refs/heads"], files: [".git/config": Data("[core]\n".utf8)]),
            into: baseline)
        #expect(FileManager.default.fileExists(atPath: baseline + "/.git/objects/ab/cd"))
        #expect(FileManager.default.fileExists(atPath: baseline + "/.git/modules/m/objects/ab/cd"))
        #expect(FileManager.default.fileExists(atPath: baseline + "/.git/refs/heads"))
        #expect(try Data(contentsOf: URL(filePath: baseline + "/.git/config")) == Data("[core]\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: baseline + "/.git/logs"))
        #expect(!FileManager.default.fileExists(atPath: baseline + "/.git/FETCH_HEAD"))
    }

    // A folder of the git folder swapped for a link takes nothing from where it points.
    @Test func refusesALinkOnTheWayIntoTheGitFolder() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(path: "outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appending(path: "exclude"))
        let git = root.appending(path: "app/.git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: git.appending(path: "info").path, withDestinationPath: outside.path)
        let baseline = root.appending(path: "baseline").path(percentEncoded: false)

        #expect(throws: HostFileError.self) {
            try HostFiles().cloneGitFolder(
                GitFolderPlan(
                    items: [
                        GitFolderPlan.Item(
                            gitDir: git.path(percentEncoded: false), name: "info/exclude",
                            destination: ".git/info/exclude")
                    ]), into: baseline)
        }
        #expect(!FileManager.default.fileExists(atPath: baseline + "/.git/info/exclude"))
    }
}
