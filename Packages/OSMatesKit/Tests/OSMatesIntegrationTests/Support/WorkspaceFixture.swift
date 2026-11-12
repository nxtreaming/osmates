import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// A repository on the Mac for a workspace's push and diff (ADR-0082): tracked, untracked and ignored files, a submodule,
// a link, executables, return path files, and a configuration with credentials that must not reach the guest.
struct WorkspaceFixture {
    let root: URL
    let repository: URL
    static let token = "ghp_osmatesFixtureToken0123456789"

    // The files and links of a tree, by path below it, with a file's SHA-256 and mode or a link's target; .git
    // folders, node_modules, build and debug.log are left out, as git leaves them out.
    struct Item: Equatable, CustomStringConvertible {
        var sha256: String?
        var executable: Bool
        var target: String?

        var description: String {
            target.map { "-> \($0)" } ?? "\(sha256?.prefix(12) ?? "") \(executable ? "755" : "644")"
        }
    }

    init(in directory: URL, small: Bool = false) throws {
        root = directory.appending(path: "workspace-\(UUID().uuidString.prefix(8))")
        repository = root.appending(path: "app")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        let library = root.appending(path: "lib")
        try Self.write("lib\n", to: library.appending(path: "lib.c"))
        try git(["init", "-q", "-b", "main"], in: library)
        try git(["add", "-A"], in: library)
        try git(["commit", "-q", "-m", "lib"], in: library)

        let files: [String: String] = [
            "README.md": "# app\n", "src/main.c": "int main(void) {\n    return 0;\n}\n", "src/gone.c": "gone\n",
            "run.sh": "#!/bin/sh\necho run\n", "tool.sh": "#!/bin/sh\necho tool\n", ".mcp.json": "{}\n",
            ".gitignore": "build/\nnode_modules/\n*.log\n", ".gitattributes": "*.png binary\n",
            ".husky/pre-commit": "#!/bin/sh\nexit 0\n", "docs/CLAUDE.md": "# notes\n",
            ".github/workflows/ci.yml": "on: push\n", "package.json": "{\"name\": \"app\"}\n",
            ".vscode/tasks.json": "{}\n", "keep.log": "tracked though ignored\n",
        ]
        for (path, text) in files where !small || ["README.md", "src/main.c", ".mcp.json"].contains(path) {
            try Self.write(text, to: repository.appending(path: path))
        }
        if !small {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: repository.appending(path: "tool.sh").path)
        }
        try FileManager.default.createSymbolicLink(
            atPath: repository.appending(path: "link").path, withDestinationPath: "src/main.c")
        try git(["init", "-q", "-b", "main"], in: repository)
        if !small {
            try git(["submodule", "add", "-q", library.path(percentEncoded: false), "vendor/lib"], in: repository)
        }
        try git(["add", "-A"], in: repository)
        if !small {
            try git(["add", "-f", "keep.log"], in: repository)
        }
        try git(["commit", "-q", "-m", "app"], in: repository)
        try git(["remote", "add", "origin", "https://dat:\(Self.token)@example.com/app.git"], in: repository)
        try git(["config", "credential.helper", "store"], in: repository)
        try git(
            ["config", "http.https://example.com/.extraheader", "AUTHORIZATION: bearer \(Self.token)"], in: repository)
        // Uncommitted, untracked and ignored.
        try Self.write("# app, edited on the Mac\n", to: repository.appending(path: "README.md"))
        try Self.write("untracked\n", to: repository.appending(path: "notes.txt"))
        try Self.write("noise\n", to: repository.appending(path: "debug.log"))
        try Self.write("ignored\n", to: repository.appending(path: "node_modules/x/index.js"))
    }

    // A file's modification time as lstat gives it, to the nanosecond.
    static func modified(_ url: URL) throws -> timespec {
        var status = stat()
        guard lstat(url.path(percentEncoded: false), &status) == 0 else { throw POSIXError(.ENOENT) }
        return status.st_mtimespec
    }

    static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // The Mac's own git, with neither the person's nor the system's configuration.
    @discardableResult
    func git(_ arguments: [String], in folder: URL) throws -> String {
        let developer = try IntegrationEnvironment.run(URL(filePath: "/usr/bin/xcode-select"), ["-p"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/env"),
            [
                "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1",
                URL(filePath: developer).appending(path: "usr/bin/git").path(percentEncoded: false), "-c",
                "user.name=Test", "-c", "user.email=test@example.com", "-c", "protocol.file.allow=always", "-C",
                folder.path(percentEncoded: false),
            ] + arguments)
    }

    // A copy of the folder as it was pushed, with the patch applied by git as a person would.
    func applied(_ patch: String) throws -> URL {
        let copy = root.appending(path: "applied-\(UUID().uuidString.prefix(6))")
        try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/ditto"), [repository.path(percentEncoded: false), copy.path(percentEncoded: false)])
        try git(["apply", "--check", patch], in: copy)
        try git(["apply", patch], in: copy)
        return copy
    }

    static let leftOut = ["./.git", "./vendor/lib/.git", "./node_modules", "./build"]

    // The same listing a guest's shell gives with `guestListing`.
    static func items(of folder: URL) throws -> [String: Item] {
        let script = "cd \"$1\" && " + guestListing
        return parse(try IntegrationEnvironment.run(URL(filePath: "/bin/sh"), ["-c", script, "sh", folder.path]))
    }

    // One line per file or link: its path, then `f <sha256> <mode>` or `l <target>`; a POSIX shell's, with
    // shasum on the Mac and sha256sum in Linux.
    static let guestListing = """
        hash() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
        mode() { if stat -c %a "$1" >/dev/null 2>&1; then stat -c %a "$1"; else stat -f %Lp "$1"; fi; }
        find . \\( -path ./.git -o -path ./vendor/lib/.git -o -path ./node_modules -o -path ./build \\) -prune -o \\
          \\( -type f -o -type l \\) -print | grep -v '^./debug.log$' | sort | while IFS= read -r p; do
          if [ -L "$p" ]; then printf '%s\\tl\\t%s\\n' "$p" "$(readlink "$p")";
          else printf '%s\\tf\\t%s\\t%s\\n' "$p" "$(hash "$p")" "$(mode "$p")"; fi
        done
        """

    static func parse(_ listing: String) -> [String: Item] {
        var items: [String: Item] = [:]
        for line in listing.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            let path = String(fields[0].dropFirst(2))
            if fields[1] == "l" {
                items[path] = Item(sha256: nil, executable: false, target: fields[2])
            } else if fields.count == 4 {
                let mode = Int(fields[3], radix: 8) ?? 0
                items[path] = Item(sha256: fields[2], executable: mode & 0o100 != 0, target: nil)
            }
        }
        return items
    }
}
