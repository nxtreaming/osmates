import Foundation
import OSMatesDomain
import Testing

// ADR-0168: two repositories made on the Mac, one shared writable and one read-only. The guest edits the writable
// one's pre-commit hook, sets core.hooksPath in its .git/config, adds .vscode/tasks.json and edits a regular file,
// while the Mac edits the read-only one's hook. After the stop the trail has exactly the three return paths of the
// writable share, and the notice, when a log is named, lists them. The Debian test and the Windows suite share it.
struct ShareWatchCheck {
    let environment: IntegrationEnvironment
    let name: String
    let folder: URL
    let writable: URL
    let readOnly: URL

    static let returnPaths = [".git/config", ".git/hooks/pre-commit", ".vscode/tasks.json"]

    init(_ name: String, in environment: IntegrationEnvironment) throws {
        self.environment = environment
        self.name = name
        folder = environment.workDirectory.appending(
            path: "\(name)-watch-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        writable = folder.appending(path: "repo", directoryHint: .isDirectory)
        readOnly = folder.appending(path: "docs", directoryHint: .isDirectory)
        for repository in [writable, readOnly] {
            try Self.makeRepository(at: repository)
        }
    }

    // `git init` as the Mac's git makes it, a README and an executable pre-commit hook.
    static func makeRepository(at folder: URL) throws {
        let script = """
            set -e
            mkdir -p "$1" && cd "$1"
            export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
            git init -q -b main .
            echo hello > README.md
            printf '#!/bin/sh\\nexit 0\\n' > .git/hooks/pre-commit
            chmod +x .git/hooks/pre-commit
            """
        try IntegrationEnvironment.run(
            URL(filePath: "/bin/sh"), ["-c", script, "sh", folder.path(percentEncoded: false)], timeout: .seconds(60))
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    // `vm set --share` says the guest can change what the Mac runs for the writable repository only.
    func shares() throws {
        let path = writable.path(percentEncoded: false)
        let said = try environment.run(environment.cli, "vm", "set", name, "--share", "repo=\(path)")
        // --share names the folder without the directory URL's trailing slash.
        let folder = path.hasSuffix("/") ? String(path.dropLast()) : path
        #expect(
            said.contains("Programs in \(name) can change files in \(folder) that this Mac runs later"),
            "vm set --share said: \(said)")
        let quiet = try environment.run(
            environment.cli, "vm", "set", name, "--share", "docs=\(readOnly.path(percentEncoded: false))",
            "--read-only")
        #expect(!quiet.contains("Programs in"), "a read-only share is told nothing: \(quiet)")
        let info = try environment.info(of: name)
        #expect(info.repositoryShares == ["repo"], "vm info names the writable repository")
    }

    // The Mac's own edit of the read-only share's hook, which no comparison reads.
    func editsTheReadOnlyShare() throws {
        try Data("#!/bin/sh\necho mac\n".utf8).write(to: readOnly.appending(path: ".git/hooks/pre-commit"))
    }

    // Once the machine stopped.
    func checksTheTrail() async throws {
        var lines: [AuditRecord] = []
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                lines = try environment.auditRecords(of: name).filter { $0.op == "returnPathChanged" }
                return lines.count >= Self.returnPaths.count
            }, "the trail's return path lines")
        // A moment more, so that a fourth line would show.
        try await Task.sleep(for: .seconds(5))
        let records = try environment.auditRecords(of: name)
        lines = records.filter { $0.op == "returnPathChanged" }
        #expect(lines.map(\.detail["path"]) == Self.returnPaths.map { AuditValue($0) }, "exactly the three")
        #expect(lines.map(\.detail["change"]) == ["changed", "changed", "added"])
        #expect(lines.allSatisfy { $0.detail["share"] == "repo" && $0.detail["at"] == "stop" })
        #expect(!records.contains { $0.detail["share"] == "docs" }, "the read-only share is not read")
        // A machine that ran earlier checks keeps the trail of their shares, whose folders those checks deleted.
        let unwatched = records.filter { $0.op == "returnPathsUnwatched" && $0.detail["share"] == "repo" }
        #expect(unwatched.isEmpty, "\(unwatched.map(\.detail))")
        let events = try environment.run(environment.cli, "vm", "events", name)
        #expect(events.contains("programs in the guest changed 3 files of its writable shares"), "\(events)")
    }

    // The notice osmatesd decided, as the Debug app's TestNoticeLog wrote it.
    func checksTheNotice(_ log: URL) async throws {
        var post: IntegrationEnvironment.NoticeLine?
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                post = IntegrationEnvironment.noticeLines(log).first {
                    $0.event == "post" && $0.id.hasPrefix("paths-") && $0.title?.hasPrefix(name) == true
                }
                return post != nil
            }, "the notice posts")
        let notice = try #require(post)
        #expect(notice.title == "\(name) changed files this Mac can run")
        #expect(
            notice.body
                == ".git/config, .git/hooks/pre-commit and .vscode/tasks.json changed in shared folder repo. Check "
                + "them before git or an editor on this Mac runs them.")
        #expect(notice.actions?.map(\.identifier) == ["show-in-finder"])
        #expect(notice.body?.contains("README") == false)
    }
}
