import Foundation
import Testing

// ADR-0168. share-watch: the steps of the Debian test on the run's Windows machine, through PowerShell, the hooks path
// written into .git/config as Git for Windows would. The machine stops at the end and the shares go.
extension IntegrationTests.Windows {
    func reportsTheReturnPathsAShareChanged(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let check = try ShareWatchCheck(name, in: environment)
        defer {
            check.remove()
            _ = try? environment.run(environment.cli, "vm", "set", name, "--unshare", "repo", "--unshare", "docs")
        }
        try check.shares()
        let root = try await sharesDrive(of: name, in: environment)
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                let listed = try environment.guestOutput(name, "cmd.exe", "/c", "dir", "/b", root)
                return listed.contains("repo") && listed.contains("docs")
            }, "Windows lists both shares")

        let repo = "\(root)repo"
        let edits = """
            $ErrorActionPreference = 'Stop'
            [IO.File]::WriteAllText('\(repo)\\.git\\hooks\\pre-commit', "#!/bin/sh`necho guest`n")
            [IO.File]::AppendAllText('\(repo)\\.git\\config', "[core]`n`thooksPath = C:/osmates-hooks`n")
            New-Item -ItemType Directory -Force '\(repo)\\.vscode' | Out-Null
            [IO.File]::WriteAllText('\(repo)\\.vscode\\tasks.json', '{"version": "2.0.0", "tasks": []}')
            [IO.File]::AppendAllText('\(repo)\\README.md', "guest`n")
            """
        _ = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", edits)
        try check.editsTheReadOnlyShare()
        try await run.stops()
        try await check.checksTheTrail()
    }
}
