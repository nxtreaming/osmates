import Foundation
import OSMatesDomain
import Testing

// ADR-0168 on a library Debian 13 machine: a writable share holding a repository and a read-only one, set before the
// start so that the baseline is the one read at `starting`; the guest's edits of a hook, of core.hooksPath, of the
// editor's tasks and of a regular file; at the stop exactly three return path lines and a notice that lists them.
// Needs a Debug build for the app's TestNoticeLog.
extension IntegrationTests.CloudImages {
    @Test(.timeLimit(.minutes(60))) func reportsTheReturnPathsAShareChanged() async throws {
        let environment = try #require(environment)
        let log = environment.workDirectory.appending(path: "share-watch-notices-\(UUID().uuidString).jsonl")
        try await IntegrationEnvironment.quitTheApp()
        try environment.writeDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog", log.path)
        defer {
            environment.deleteDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog")
            if let text = try? String(contentsOf: log, encoding: .utf8) {
                Attachment.record(text, named: "notices.jsonl")
            }
            try? FileManager.default.removeItem(at: log)
        }
        let name = "it-share-watch-\(UUID().uuidString.prefix(6).lowercased())"
        try environment.run(
            environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "4G", "--disk", "16G",
            "--user", "osmates", timeout: .seconds(2700))
        defer { environment.remove(name) }
        let check = try ShareWatchCheck(name, in: environment)
        defer { check.remove() }
        try check.shares()
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        try installGit(in: name, environment)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                let listed = (try? environment.guestOutput(name, "ls", "/mnt/osmates")) ?? ""
                return listed.contains("repo") && listed.contains("docs")
            }, "the guest lists both shares")

        let edits = """
            set -e
            cd /mnt/osmates/repo
            printf '#!/bin/sh\\necho guest\\n' > .git/hooks/pre-commit
            git -c safe.directory='*' config core.hooksPath /tmp/osmates-hooks
            mkdir -p .vscode
            printf '{"version": "2.0.0", "tasks": []}\\n' > .vscode/tasks.json
            echo guest >> README.md
            """
        _ = try environment.guestOutput(name, options: ["--user", "osmates"], "sh", "-c", edits)
        try check.editsTheReadOnlyShare()
        try environment.run(environment.cli, "vm", "stop", name, timeout: .seconds(180))

        try await check.checksTheTrail()
        try await check.checksTheNotice(log)
    }
}
