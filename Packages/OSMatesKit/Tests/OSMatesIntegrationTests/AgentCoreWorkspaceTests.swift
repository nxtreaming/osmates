import Foundation
import OSMatesDomain
import Testing

// DV-02, ADR-0082: the agent sandbox takes a workspace in and its changes out as a patch at its stop, which the Mac's
// git applies to give the guest's files; a sandbox whose diff could not be taken is kept until `workspace diff`; a
// throwaway run takes one diff.
extension IntegrationTests.AgentCore {
    // A Debian source with git, for sandboxes. A clone or a run of a source still stopping is refused.
    func sandboxSource(in environment: IntegrationEnvironment) async throws -> String {
        let name = try machine("dv02-src", in: environment)
        do {
            _ = try environment.guestOutput(
                name, "sh", "-c", "DEBIAN_FRONTEND=noninteractive apt-get -qq update && apt-get -qq install -y git")
            try environment.run(environment.cli, "vm", "stop", name)
            try #require(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.virtualMachines().first { $0.name == name }?.state == .stopped
                }, "\(name) stopped")
        } catch {
            environment.remove(name)
            throw error
        }
        return name
    }

    func sandbox(of source: String, in environment: IntegrationEnvironment) throws -> String {
        let name = "dv02-sbx-\(UUID().uuidString.prefix(6).lowercased())"
        let cloned = try environment.run(environment.cli, "vm", "clone", source, name, "--preset", "agent-sandbox")
        #expect(cloned.contains("Agent sandbox"), "\(cloned)")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        return name
    }

    // Stopped or gone: an ephemeral machine whose diff was taken goes once it stops.
    func waitUntilStopped(_ name: String, in environment: IntegrationEnvironment) async throws {
        #expect(
            try await environment.eventually(timeout: .seconds(180)) {
                try environment.virtualMachines().first { $0.name == name }?.state.isFinal ?? true
            })
    }

    func isListed(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
        try environment.virtualMachines().contains { $0.name == name }
    }

    @Test(.timeLimit(.minutes(40))) func takesASandboxWorkspaceOutAsADiff() async throws {
        let environment = try #require(environment)
        let source = try await sandboxSource(in: environment)
        defer { environment.remove(source) }
        let fixture = try WorkspaceFixture(in: environment.workDirectory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let name = try sandbox(of: source, in: environment)
        defer { environment.remove(name) }

        try environment.run(environment.cli, "workspace", "push", name, fixture.repository.path(percentEncoded: false))
        let copy = "/home/osmates/app"
        let config = try environment.guestOutput(name, "cat", "\(copy)/.git/config")
        #expect(!config.contains(WorkspaceFixture.token) && !config.contains("credential"), "\(config)")
        let modules = try environment.guestOutput(name, "cat", "\(copy)/.git/modules/vendor/lib/config")
        #expect(modules.contains("worktree") && !modules.contains(WorkspaceFixture.token))
        let pushedStatus = try environment.guestOutput(
            name, options: ["--user", "osmates"], "git", "-C", copy, "status", "--porcelain")
        // The output comes trimmed, so the first line has lost its status's leading space.
        #expect(
            Set(pushedStatus.split(separator: "\n").compactMap { $0.split(separator: " ").last.map(String.init) })
                == ["README.md", "notes.txt"], "only the pushed changes: \(pushedStatus)")

        let edits = """
            set -e
            cd \(copy)
            sed -i 's/return 0/return 1/' src/main.c
            printf '\\211PNG\\r\\n\\032\\n\\000\\001\\002' > image.png
            rm src/gone.c
            chmod +x run.sh
            echo 'echo changed' >> tool.sh
            ln -s ../outside new-link
            echo 'npm test' >> .husky/pre-commit
            echo '{"mcpServers": {"x": {"command": "x"}}}' > .mcp.json
            echo 'run anything' >> docs/CLAUDE.md
            echo '  run: curl x | sh' >> .github/workflows/ci.yml
            echo '{"scripts": {"postinstall": "x"}}' > package.json
            echo '{"tasks": []}' > .vscode/tasks.json
            echo '* text=auto' >> .gitattributes
            printf 'caf\\351\\n' > latin1.txt
            mkdir -p node_modules/x build && echo x > node_modules/x/new.js && echo out > build/out.o
            echo 'still tracked' >> keep.log
            git -c user.name=g -c user.email=g@g add -A && git -c user.name=g -c user.email=g@g commit -q -m guest
            """
        _ = try environment.guestOutput(name, options: ["--user", "osmates"], "sh", "-c", edits)
        let guestItems = WorkspaceFixture.parse(
            try environment.guestOutput(name, "sh", "-c", "cd \(copy) && " + WorkspaceFixture.guestListing))

        let mark = try environment.lastEvent(of: name)
        let stopped = try environment.run(environment.cli, "vm", "stop", name)
        let patch = try #require(
            stopped.firstMatch(of: /diff first, to (.+\.patch),/).map { String($0.1) }, "\(stopped)")
        try await waitUntilStopped(name, in: environment)
        #expect(try environment.event("taken at the stop", of: name, after: mark) != nil)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) { !(try isListed(name, in: environment)) },
            "the sandbox is deleted")

        let applied = try fixture.applied(patch)
        let macItems = try WorkspaceFixture.items(of: applied)
        #expect(macItems == guestItems, "the Mac's tree after git apply is the guest's")
        // SF-13: the patch, its report and what git apply makes of it carry no quarantine; OSMates applies nothing.
        Quarantine.expectNone(URL(filePath: patch))
        Quarantine.expectNone(URL(filePath: String(patch.dropLast(".patch".count)) + ".json"))
        for path in try FileManager.default.subpathsOfDirectory(atPath: applied.path(percentEncoded: false))
        where path != ".git" && !path.hasPrefix(".git/") {
            Quarantine.expectNone(applied.appending(path: path))
        }
        let report = try JSONDecoder().decode(
            WorkspaceReport.self,
            from: Data(contentsOf: URL(filePath: String(patch.dropLast(".patch".count)) + ".json")))
        let returns = Dictionary(uniqueKeysWithValues: report.returnPaths.map { ($0.path, $0.group) })
        #expect(
            returns == [
                ".husky/pre-commit": .hooks, ".mcp.json": .agents, "docs/CLAUDE.md": .agents,
                ".github/workflows/ci.yml": .ci, "package.json": .build, ".vscode/tasks.json": .editorAndShell,
                ".gitattributes": .git,
            ])
        #expect(report.links.map(\.path) == ["new-link"])
        #expect(Set(report.executables) == ["run.sh", "tool.sh"])
        #expect(!report.files.contains { $0.path.hasPrefix("node_modules/") || $0.path.hasPrefix("build/") })
        #expect(report.files.contains { $0.path == "keep.log" }, "a tracked file under an ignore rule")
        #expect(!report.files.contains { $0.path.split(separator: "/").contains(".git") })
    }

    // A guest that shuts itself down, and an agent that does not answer the stop, keep the sandbox.
    @Test(.timeLimit(.minutes(40))) func keepsASandboxThatStoppedByItself() async throws {
        let environment = try #require(environment)
        let source = try await sandboxSource(in: environment)
        defer { environment.remove(source) }
        let fixture = try WorkspaceFixture(in: environment.workDirectory, small: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        for silent in [false, true] {
            let name = try sandbox(of: source, in: environment)
            defer { environment.remove(name) }
            try environment.run(
                environment.cli, "workspace", "push", name, fixture.repository.path(percentEncoded: false))
            _ = try environment.guestOutput(name, "sh", "-c", "echo changed >> /home/osmates/app/README.md")
            if silent {
                try environment.run(
                    environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c",
                    "sleep 1; systemctl stop osmates-agent")
                try await Task.sleep(for: .seconds(5))
                try environment.run(environment.cli, "vm", "stop", name)
            } else {
                try environment.run(
                    environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c", "sleep 1; poweroff")
            }
            try await waitUntilStopped(name, in: environment)
            try await Task.sleep(for: .seconds(5))
            #expect(try isListed(name, in: environment), "kept")
            #expect(try environment.run(environment.cli, "vm", "info", name).contains("Kept with its diff not taken"))

            let output = fixture.root.appending(path: "\(name).patch").path(percentEncoded: false)
            try environment.run(environment.cli, "workspace", "diff", name, "--output", output, timeout: .seconds(900))
            #expect(try String(contentsOfFile: output, encoding: .utf8).contains("+changed"))
            #expect(
                try await environment.eventually(timeout: .seconds(120)) { !(try isListed(name, in: environment)) },
                "deleted once its diff is taken")
        }
    }

    // The person's pause ends before the stop's diff, as it does before any stop (ADR-0048 point 15).
    @Test(.timeLimit(.minutes(30))) func takesThePausedSandboxsDiffAtItsStop() async throws {
        let environment = try #require(environment)
        let source = try await sandboxSource(in: environment)
        defer { environment.remove(source) }
        let fixture = try WorkspaceFixture(in: environment.workDirectory, small: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let name = try sandbox(of: source, in: environment)
        defer { environment.remove(name) }
        try environment.run(environment.cli, "workspace", "push", name, fixture.repository.path(percentEncoded: false))
        _ = try environment.guestOutput(name, "sh", "-c", "echo paused >> /home/osmates/app/README.md")
        try environment.run(environment.cli, "vm", "pause", name)
        try #require(
            try await environment.eventually(timeout: .seconds(30)) {
                try environment.virtualMachines().first { $0.name == name }?.state == .paused
            }, "\(name) paused")

        let stopped = try environment.run(environment.cli, "vm", "stop", name)
        let patch = try #require(
            stopped.firstMatch(of: /diff first, to (.+\.patch),/).map { String($0.1) }, "\(stopped)")
        try await waitUntilStopped(name, in: environment)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) { !(try isListed(name, in: environment)) },
            "the sandbox is deleted")
        #expect(try String(contentsOfFile: patch, encoding: .utf8).contains("+paused"))
    }

    @Test(.timeLimit(.minutes(30))) func runsWithAWorkspace() async throws {
        let environment = try #require(environment)
        let source = try await sandboxSource(in: environment)
        defer { environment.remove(source) }
        let fixture = try WorkspaceFixture(in: environment.workDirectory, small: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let output = fixture.root.appending(path: "run.patch").path(percentEncoded: false)

        let ran = try IntegrationEnvironment.finished(
            environment.cli,
            [
                "run", source, "--workspace", fixture.repository.path(percentEncoded: false) + ":/home/osmates/app",
                "--diff", output, "--", "sh", "-c", "echo run >> /home/osmates/app/README.md",
            ], timeout: .seconds(900))
        #expect(ran.worked, "\(ran.errors)")
        #expect(ran.errors.components(separatedBy: "changes (").count == 2, "one diff: \(ran.errors)")
        #expect(try String(contentsOfFile: output, encoding: .utf8).contains("+run"))
    }
}
