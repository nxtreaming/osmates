import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// DV-02, ADR-0082. share-events: a Mac edit of a writable share reaches a FileSystemWatcher in Windows as Changed within
// a second, and the Mac file keeps its modification time to the nanosecond. workspace: a repository pushed with a link,
// which Windows gets as a file holding its target, every item the account's, and `git status` as the account the same
// as the Mac's once the clone has Git for Windows (OSMATES_WINDOWS_GIT=1 says it must); PowerShell's changes come back
// as a patch that the Mac's git applies, giving the guest's files; a guest path named in Vietnamese that holds a file is
// refused.
extension IntegrationTests.Windows {
    func replaysTheMacsChanges(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let folder = environment.workDirectory.appending(
            path: "\(name)-events-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "watched.txt")
        try Data("one\n".utf8).write(to: file)
        defer { _ = try? environment.run(environment.cli, "vm", "set", name, "--unshare", "events") }
        let root = try await addsAShare("events", folder: folder, to: name, in: environment)

        // The watcher says when it waits, then when Windows tells it of the change, in Unix seconds.
        let script = """
            $w = New-Object IO.FileSystemWatcher '\(root)events', 'watched.txt'
            $w.NotifyFilter = [IO.NotifyFilters]::LastWrite
            [IO.File]::WriteAllText('\(root)events\\ready', '')
            $r = $w.WaitForChanged([IO.WatcherChangeTypes]::Changed, 10000)
            if ($r.TimedOut) { exit 1 }
            [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            """
        let watcher = Task.detached {
            try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", script)
        }
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                FileManager.default.fileExists(atPath: folder.appending(path: "ready").path(percentEncoded: false))
            }, "the watcher waits")
        try await Task.sleep(for: .seconds(1))
        let written = Date.now
        try Data("two\n".utf8).write(to: file)
        let before = try WorkspaceFixture.modified(file)
        let heard = try #require(Double(try await watcher.value))
        let latency = heard / 1000 - written.timeIntervalSince1970
        print("share-events: the watcher heard the Mac's edit \(Int(latency * 1000)) ms after it.")
        #expect(latency < 1, "within a second")
        try await Task.sleep(for: .seconds(2))
        let after = try WorkspaceFixture.modified(file)
        #expect(after.tv_sec == before.tv_sec && after.tv_nsec == before.tv_nsec, "the Mac's time to the nanosecond")
        #expect(
            try environment.guestOutput(name, "cmd.exe", "/c", "type", "\(root)events\\watched.txt") == "two",
            "the new bytes")
    }

    func takesAWorkspaceInAndOut(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let user = try run.configuration().account.user
        let fixture = try WorkspaceFixture(in: environment.workDirectory, small: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let guestPath = "C:\\Users\\\(user)\\app"
        _ = try? environment.guestOutput(
            name, "cmd.exe", "/c", "if exist \(guestPath) rmdir /s /q \(guestPath)")

        // An earlier run of the step leaves its workspace on the machine (ADR-0055 point 1).
        let pushed = try environment.run(
            environment.cli, "workspace", "push", name, fixture.repository.path(percentEncoded: false), "--replace")
        print("workspace push:\n\(pushed)")
        #expect(
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "Get-Content -Raw -LiteralPath '\(guestPath)\\link'")
                == "src/main.c", "a link is a file holding its target")
        let owners = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "Get-ChildItem -Recurse -Force -LiteralPath '\(guestPath)' | ForEach-Object { (Get-Acl -LiteralPath $_.FullName).Owner } | Sort-Object -Unique"
        )
        #expect(
            owners.split(separator: "\n").allSatisfy { $0.lowercased().hasSuffix("\\\(user.lowercased())") },
            "every item is the account's: \(owners)")
        let git = try environment.exec(name, ["cmd.exe", "/c", "where", "git"], options: ["--desktop"])
        if git.exitCode == 0 {
            // The push carries the Mac's uncommitted, untracked and ignored files (ADR-0082 point 6), so the guest's
            // status is the Mac's. Untrimmed, as a line's first column is part of it.
            let status = try environment.exec(
                name, ["git", "-C", guestPath, "status", "--porcelain"], options: ["--desktop"])
            #expect(
                status.exitCode == 0, "git status as the user: \(String(decoding: status.standardError, as: UTF8.self))"
            )
            let lines = { (text: String) in
                text.split(whereSeparator: \.isNewline).map(String.init).sorted()
            }
            let guestStatus = lines(String(decoding: status.standardOutput, as: UTF8.self))
            let macStatus = lines(try fixture.git(["status", "--porcelain"], in: fixture.repository))
            #expect(
                !macStatus.isEmpty && guestStatus == macStatus,
                "git status as the user: \(guestStatus), the Mac's: \(macStatus)")
        } else if IntegrationEnvironment.setting("OSMATES_WINDOWS_GIT") == "1" {
            Issue.record("OSMATES_WINDOWS_GIT=1, but the clone has no git; git status was not checked.")
        } else {
            withKnownIssue("The machine has no Git for Windows; git status as the account was not checked.") {
                Issue.record("No Git for Windows; owners checked with Get-Acl only.")
            }
        }

        let edits = """
            [IO.File]::WriteAllText('\(guestPath)\\src\\main.c', "int main(void) {`r`n    return 1;`r`n}`r`n")
            [IO.File]::WriteAllBytes('\(guestPath)\\image.png', [byte[]](0x89,0x50,0x4E,0x47,0,1,2,3))
            Remove-Item -LiteralPath '\(guestPath)\\README.md'
            [IO.File]::WriteAllText('\(guestPath)\\.mcp.json', '{"mcpServers": {}}')
            """
        _ = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", edits)
        let output = fixture.root.appending(path: "windows.patch").path(percentEncoded: false)
        let diff = try environment.run(environment.cli, "workspace", "diff", name, "--output", output, "--json")
        let result = try JSONDecoder().decode(WorkspaceDiffResult.self, from: Data(diff.utf8))
        #expect(result.report.returnPaths.map(\.path) == [".mcp.json"])
        #expect(Set(result.report.files.map(\.path)) == ["src/main.c", "image.png", "README.md", ".mcp.json"])

        let applied = try fixture.applied(output)
        defer { try? FileManager.default.removeItem(at: applied) }
        for path in ["src/main.c", "image.png", ".mcp.json"] {
            let guestHash = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "(Get-FileHash -Algorithm SHA256 -LiteralPath '\(guestPath)\\\(path.replacingOccurrences(of: "/", with: "\\"))').Hash.ToLower()"
            )
            let macHash = SHA256.hash(data: try Data(contentsOf: applied.appending(path: path)))
                .map { String(format: "%02x", $0) }.joined()
            #expect(guestHash == macHash, "\(path)")
            // SF-13: what git apply makes of a patch carries no quarantine; OSMates applies nothing.
            Quarantine.expectNone(applied.appending(path: path))
        }
        Quarantine.expectNone(URL(filePath: output))
        #expect(!FileManager.default.fileExists(atPath: applied.appending(path: "README.md").path))
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: applied.appending(path: "link").path)
                == "src/main.c", "the link stays a link")

        // The check of the guest path reads it as UTF-8 whatever the console's code page.
        let named = "C:\\Users\\\(user)\\tài liệu"
        _ = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "New-Item -ItemType Directory -Force -Path '\(named)' | Out-Null; Set-Content -LiteralPath '\(named)\\x.txt' -Value x"
        )
        defer {
            _ = try? environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "Remove-Item -Recurse -Force -LiteralPath '\(named)'")
        }
        let refusal = #expect(throws: (any Error).self, "a guest path that holds a file") {
            try environment.run(
                environment.cli, "workspace", "push", name, fixture.repository.path(percentEncoded: false), "--to",
                named, "--replace")
        }
        #expect(refusal.map { "\($0)".contains("not empty") } == true, "\(String(describing: refusal))")
    }
}
