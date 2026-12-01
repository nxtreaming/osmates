import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess
import Testing

@testable import OSMatesPlatform

// The Mac's git, which reads a workspace's repository and runs nothing the repository configures (ADR-0082 point 6).
@Suite(.timeLimit(.minutes(1))) struct SystemGitTests {
    // A folder of the test's own, resolved, as git names /var as /private/var.
    static func folder() throws -> URL {
        try HostFilesTests.temporaryRoot()
    }

    // The test's own git calls, with neither the person's nor the system's configuration.
    @discardableResult
    static func git(_ arguments: [String], in folder: URL) async throws -> String {
        let developer = try #require(await SystemGit.activeDeveloperFolder())
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        let ran = try await ChildProcess.run(
            URL(filePath: developer).appending(path: "usr/bin/git"),
            ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "protocol.file.allow=always"]
                + arguments, environment: environment, in: folder, within: .seconds(30))
        guard ran.status == 0, !ran.timedOut else {
            let said = String(decoding: ran.output + ran.errors, as: UTF8.self)
            throw POSIXError(.EINVAL, userInfo: [NSLocalizedDescriptionKey: "git \(arguments): \(said)"])
        }
        return String(decoding: ran.output, as: UTF8.self)
    }

    static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // A repository with a tracked, an untracked and an ignored file, a submodule, and an fsmonitor program in its
    // configuration and the submodule's that leaves a marker if it ever runs.
    static func repository(in root: URL) async throws -> (top: URL, marker: URL) {
        let marker = root.appending(path: "fsmonitor-ran")
        let monitor = root.appending(path: "fsmonitor.sh")
        try write("#!/bin/sh\ntouch '\(marker.path(percentEncoded: false))'\nexit 1\n", to: monitor)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: monitor.path)

        let library = root.appending(path: "lib")
        try write("lib\n", to: library.appending(path: "lib.c"))
        try await git(["init", "-q", "-b", "main"], in: library)
        try await git(["add", "-A"], in: library)
        try await git(["commit", "-q", "-m", "lib"], in: library)

        let top = root.appending(path: "app")
        try write("int a;\n", to: top.appending(path: "src/a.c"))
        try write("*.log\nbuild/\n", to: top.appending(path: ".gitignore"))
        try await git(["init", "-q", "-b", "main"], in: top)
        try await git(["submodule", "add", "-q", library.path(percentEncoded: false), "vendor/lib"], in: top)
        try await git(["add", "-A"], in: top)
        try await git(["commit", "-q", "-m", "app"], in: top)
        try write("untracked\n", to: top.appending(path: "notes.txt"))
        try write("noise\n", to: top.appending(path: "debug.log"))
        try write("out\n", to: top.appending(path: "build/out.o"))
        try await git(["config", "core.fsmonitor", monitor.path(percentEncoded: false)], in: top)
        try await git(
            ["config", "core.fsmonitor", monitor.path(percentEncoded: false)], in: top.appending(path: "vendor/lib"))
        return (top, marker)
    }

    @Test func listsTrackedAndUntrackedFilesWithoutRunningTheRepositorysPrograms() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (top, marker) = try await Self.repository(in: root)
        let git = SystemGit()

        let tree = try #require(try await git.workTree(at: top.path(percentEncoded: false)))
        #expect(tree.top == top.path(percentEncoded: false) && !tree.isLinked && tree.commit?.count == 40)
        #expect(tree.objectFormat == .sha1 && tree.submodules.map(\.path) == ["vendor/lib"])
        let files = Set(try await git.listFiles(tree))
        #expect(files.isSuperset(of: [".gitignore", "src/a.c", "notes.txt", ".gitmodules", "vendor/lib/lib.c"]))
        #expect(!files.contains("debug.log") && !files.contains("build/out.o"))
        #expect(!files.contains { $0.split(separator: "/").contains(".git") })
        let config = try await git.localConfig(gitDir: tree.commonDir)
        #expect(config.contains { $0.key == "core.fsmonitor" })
        _ = try await git.excludes(of: tree.top)
        #expect(!FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)), "no fsmonitor ran")
    }

    // ls-files reads core.excludesFile from every scope of the tree's configuration, its own among them.
    @Test func readsTheExcludesFileTheTreesGitReads() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (top, _) = try await Self.repository(in: root)
        let excludes = root.appending(path: "ignore-these")
        try Self.write("*.secret\n", to: excludes)
        try await Self.git(["config", "core.excludesFile", excludes.path(percentEncoded: false)], in: top)

        #expect(try await SystemGit().excludes(of: top.path(percentEncoded: false)) == "*.secret\n")
    }

    @Test func knowsASHA256RepositoryItsHooksPathAndAlternates() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let top = root.appending(path: "sha")
        try Self.write("a\n", to: top.appending(path: "a.txt"))
        try await Self.git(["init", "-q", "-b", "main", "--object-format=sha256"], in: top)
        try await Self.git(["add", "-A"], in: top)
        try await Self.git(["commit", "-q", "-m", "a"], in: top)
        try await Self.git(["config", "core.hooksPath", ".githooks"], in: top)
        let git = SystemGit()

        let tree = try #require(try await git.workTree(at: top.path(percentEncoded: false)))
        #expect(tree.objectFormat == .sha256 && tree.commit?.count == 64)
        #expect(tree.hooksPath == ".githooks" && !tree.hasAlternates)
        try Self.write("/elsewhere/objects\n", to: top.appending(path: ".git/objects/info/alternates"))
        #expect(try await git.workTree(at: top.path(percentEncoded: false))?.hasAlternates == true)
    }

    @Test func aLinkedWorkTreeNamesItsCommonFolder() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (top, _) = try await Self.repository(in: root)
        let linked = root.appending(path: "feature")
        try await Self.git(["worktree", "add", "-q", "-b", "feature", linked.path(percentEncoded: false)], in: top)

        let tree = try #require(try await SystemGit().workTree(at: linked.path(percentEncoded: false)))
        #expect(tree.isLinked)
        #expect(tree.commonDir == top.appending(path: ".git").path(percentEncoded: false))
        #expect(tree.gitDir == top.appending(path: ".git/worktrees/feature").path(percentEncoded: false))
        #expect(
            try await SystemGit().workTree(at: root.path(percentEncoded: false)) == nil, "a folder outside any tree")
    }

    @Test func reportsAMissingGit() async {
        let git = SystemGit(developerFolder: { "/nonexistent" })
        await #expect(throws: ServiceError.gitUnavailable) { _ = try await git.workTree(at: "/tmp") }
    }

    @Test func namesBlobsAsGitDoes() throws {
        #expect(SystemGit().blobName(of: [], format: .sha1) == "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391")
        #expect(
            SystemGit().blobName(of: Array("hello\n".utf8), format: .sha256)
                == "2cf8d83d9ee29543b34a87727421fdecb7e3f3a183d337639025de576db9ebb4")
    }
}
