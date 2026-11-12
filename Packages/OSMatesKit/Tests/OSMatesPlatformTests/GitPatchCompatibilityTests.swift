import CryptoKit
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// Every patch the writer makes for its corpus applies with the Mac's git to the tree it came from and gives the other,
// file for file (ADR-0082 point 9).
@Suite(.timeLimit(.minutes(1))) struct GitPatchCompatibilityTests {
    enum Item: Equatable {
        case file([UInt8], executable: Bool = false)
        case link(String)

        var mode: GitFileMode {
            switch self {
            case .file(_, let executable): executable ? .executable : .regular
            case .link: .link
            }
        }

        var content: [UInt8] {
            switch self {
            case .file(let bytes, _): bytes
            case .link(let target): Array(target.utf8)
            }
        }
    }

    static func text(_ text: String, executable: Bool = false) -> Item {
        .file(Array(text.utf8), executable: executable)
    }

    static let long = (1...200).map { "line \($0)\n" }.joined()
    static let edited = (1...200).map { $0 % 37 == 0 ? "changed \($0)\n" : "line \($0)\n" }.joined() + "tail\n"
    static let binary: [UInt8] =
        [0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 13] + (0..<3000).map { UInt8(truncatingIfNeeded: $0 * 7) }

    static let before: [String: Item] = [
        "src/main.c": text("int main(void) {\n    return 0;\n}\n"),
        "src/gone.c": text("bye\n"),
        "long.txt": text(long),
        "crlf.txt": text("one\r\ntwo\r\nthree\r\n"),
        "latin1.txt": .file(Array("caf".utf8) + [0xE9, 0x0A] + Array("na".utf8) + [0xEF, 0x76, 0x65, 0x0A]),
        "invalid.txt": .file([0x61, 0xFF, 0xFE, 0x0A, 0x62, 0x0A]),
        "no-newline.txt": text("first\nlast"),
        "image.png": .file(binary),
        "run.sh": text("#!/bin/sh\necho run\n"),
        "tool.sh": text("#!/bin/sh\necho tool\n", executable: true),
        "link": .link("src/main.c"),
        "link-to-file": .link("long.txt"),
        "file-to-link": text("a file\n"),
        "with space.txt": text("space\n"),
        "quote\"and\\slash.txt": text("odd\n"),
        "Tài liệu.txt": text("tiếng Việt\n"),
    ]

    static let after: [String: Item] = {
        var after = before
        after["src/main.c"] = text("int main(void) {\n    return 1;\n}\n")
        after["src/gone.c"] = nil
        after["src/new.c"] = text("int added;\n")
        after["long.txt"] = text(edited)
        after["crlf.txt"] = text("one\r\n2\r\nthree\r\n")
        after["latin1.txt"] = .file(
            Array("caf".utf8) + [0xE9, 0x21, 0x0A] + Array("na".utf8) + [0xEF, 0x76, 0x65, 0x0A])
        after["invalid.txt"] = .file([0x61, 0xFF, 0xFE, 0x0A, 0x63, 0x0A])
        after["no-newline.txt"] = text("first\nlast, still no newline")
        after["image.png"] = .file(binary.reversed())
        after["new.bin"] = .file([0, 1, 2, 3])
        after["empty"] = .file([])
        after["run.sh"] = text("#!/bin/sh\necho run\n", executable: true)
        after["tool.sh"] = text("#!/bin/sh\necho tool, changed\n", executable: true)
        after["link"] = .link("src/new.c")
        after["new-link"] = .link("../outside")
        after["link-to-file"] = text("now a file\n")
        after["file-to-link"] = .link("src/main.c")
        after["with space.txt"] = text("space, changed\n")
        after["quote\"and\\slash.txt"] = text("odd, changed\n")
        after["Tài liệu.txt"] = text("tiếng Việt, sửa\n")
        return after
    }()

    static func write(_ tree: [String: Item], into root: URL) throws {
        for (path, item) in tree {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch item {
            case .file(let bytes, let executable):
                try Data(bytes).write(to: url)
                try FileManager.default.setAttributes(
                    [.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path(percentEncoded: false))
            case .link(let target):
                try FileManager.default.createSymbolicLink(
                    atPath: url.path(percentEncoded: false), withDestinationPath: target)
            }
        }
    }

    static func read(_ root: URL, _ path: String) throws -> Item? {
        let full = root.appending(path: path).path(percentEncoded: false)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: full) else { return nil }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            return .link(try FileManager.default.destinationOfSymbolicLink(atPath: full))
        }
        let permissions = (attributes[.posixPermissions] as? Int) ?? 0
        return .file(Array(try Data(contentsOf: URL(filePath: full))), executable: permissions & 0o100 != 0)
    }

    @Test(arguments: [GitObjectFormat.sha1, .sha256])
    func gitAppliesEveryPatchOfTheCorpus(_ format: GitObjectFormat) async throws {
        let root = try HostFilesTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = root.appending(path: "repo")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try Self.write(Self.before, into: repository)
        try await SystemGitTests.git(
            ["init", "-q", "-b", "main", "--object-format=\(format.rawValue)"], in: repository)
        try await SystemGitTests.git(["add", "-A"], in: repository)
        try await SystemGitTests.git(["commit", "-q", "-m", "before"], in: repository)

        let git = SystemGit()
        var patch: [UInt8] = []
        let paths = Set(Self.before.keys).union(Self.after.keys).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for path in paths where Self.before[path] != Self.after[path] {
            let side = { (item: Item?) in
                item.map {
                    GitPatchSide(mode: $0.mode, content: $0.content, name: git.blobName(of: $0.content, format: format))
                }
            }
            patch += try GitPatch.section(
                GitPatchFile(path: path, old: side(Self.before[path]), new: side(Self.after[path])), format: format)
        }
        let file = root.appending(path: "change.patch")
        try Data(patch).write(to: file)

        try await SystemGitTests.git(["apply", "--check", file.path(percentEncoded: false)], in: repository)
        try await SystemGitTests.git(["apply", file.path(percentEncoded: false)], in: repository)
        for path in paths {
            #expect(try Self.read(repository, path) == Self.after[path], "\(path)")
        }
        try await SystemGitTests.git(["apply", "--check", "-R", file.path(percentEncoded: false)], in: repository)
    }

    // The names the host leaves out of a diff are those the Mac's git apply refuses (ADR-0082 point 8).
    @Test func refusesTheNamesGitApplyRefuses() async throws {
        let root = try HostFilesTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = root.appending(path: "repo")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try await SystemGitTests.git(["init", "-q", "-b", "main"], in: repository)
        let names = [
            "ok.txt", ".gitignore", "src/.github/ci.yml", ".git.x", "git~2", "gitmodules", ".gitmodules",
            "GITMOD~1", ".gitmodules .", "gi7eba~1", "git~1", "a/.git.", ".GIT", ".git:x", "x/.g\u{200C}it/y",
            "a\\.git", "b/GIT~1/c",
        ]
        let git = SystemGit()
        for name in names {
            for item in [Item.file(Array("x\n".utf8)), .link("target")] {
                let side = GitPatchSide(
                    mode: item.mode, content: item.content, name: git.blobName(of: item.content, format: .sha1))
                let file = root.appending(path: "\(UUID().uuidString).patch")
                try Data(try GitPatch.section(GitPatchFile(path: name, old: nil, new: side), format: .sha1))
                    .write(to: file)
                let check = ["apply", "--check", file.path(percentEncoded: false)]
                let applies = (try? await SystemGitTests.git(check, in: repository)) != nil
                let isLink = item.mode == .link
                #expect(GitApplyPath.accepts(name, isLink: isLink) == applies, "\(name), a link: \(isLink)")
            }
        }
    }
}
