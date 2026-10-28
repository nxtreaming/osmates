import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct MachinePresetTests {
    @Test func makesAnAgentSandbox() {
        let request = CloneRequest(
            source: "dev", name: "sbx", clipboard: .both,
            shares: [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))], preset: .agentSandbox)
        let applied = request.applyingPreset
        #expect(applied.isEphemeral && applied.shares == [] && applied.clipboard == .off)
        #expect(applied.preset == .agentSandbox && applied.source == "dev" && applied.name == "sbx")
        #expect(CloneRequest(source: "dev", name: "copy").applyingPreset == CloneRequest(source: "dev", name: "copy"))
        #expect(MachinePreset(rawValue: "agent-sandbox") == .agentSandbox)
    }

    // The agent sandbox records agents' sessions; any other clone keeps its source's setting (ADR-0101 point 2).
    @Test func agentSandboxRecords() {
        #expect(CloneRequest(source: "dev", name: "sbx", preset: .agentSandbox).applyingPreset.recording == .on)
        #expect(CloneRequest(source: "dev", name: "copy").applyingPreset.recording == nil, "nil keeps the source's")
    }
}

// The guest's .git gets a configuration of OSMates' own (ADR-0082 point 6).
@Suite struct GitConfigTemplateTests {
    static let mac: [GitConfigTemplate.Entry] = [
        ("core.repositoryformatversion", "1"), ("core.filemode", "true"), ("core.bare", "false"),
        ("core.hookspath", "tools/hooks"), ("core.fsmonitor", "/tmp/fsmonitor.sh"), ("core.sshCommand", "ssh -i k"),
        ("extensions.objectformat", "sha256"), ("extensions.worktreeConfig", "true"),
        ("remote.origin.url", "https://dat:ghp_secret@github.com/osmates/osmates.git"),
        ("remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"),
        ("remote.mirror.url", "ssh://git@example.com/repo.git"), ("branch.main.remote", "origin"),
        ("branch.main.merge", "refs/heads/main"),
        ("submodule.vendor/lib.url", "https://token@example.com/lib.git"), ("submodule.vendor/lib.active", "true"),
        ("credential.helper", "osxkeychain"), ("http.https://github.com/.extraheader", "AUTHORIZATION: basic x"),
        ("include.path", "~/.gitconfig.work"), ("user.name", "Dat"), ("user.email", "dat@example.com"),
        ("filter.lfs.process", "git-lfs filter-process"),
    ].map { GitConfigTemplate.Entry(key: $0.0, value: $0.1) }

    @Test(arguments: [
        (GuestOperatingSystem.linux, ["true", "true", "false", "false"]),
        (.macOS, ["true", "true", "true", "true"]), (.windows, ["false", "false", "true", "false"]),
    ])
    func writesEachSystemsCoreKeys(system: GuestOperatingSystem, values: [String]) {
        let config = GitConfigTemplate.forGuest(system, from: Self.mac)
        for (key, value) in zip(["filemode", "symlinks", "ignorecase", "precomposeunicode"], values) {
            #expect(config.contains("\t\(key) = \"\(value)\"\n"), "\(system) \(key)")
        }
        #expect(config.contains("\trepositoryformatversion = \"1\"\n"))
        #expect(config.contains("[extensions]\n\tobjectformat = \"sha256\"\n"))
    }

    @Test func keepsNoSecretAndNothingThatRuns() {
        let config = GitConfigTemplate.forGuest(.linux, from: Self.mac)
        #expect(config.contains("[remote \"origin\"]\n\turl = \"https://github.com/osmates/osmates.git\"\n"))
        #expect(config.contains("\turl = \"ssh://git@example.com/repo.git\"\n"), "an ssh login is no secret")
        #expect(config.contains("[submodule \"vendor/lib\"]\n\turl = \"https://example.com/lib.git\"\n"))
        #expect(config.contains("[branch \"main\"]\n\tremote = \"origin\"\n\tmerge = \"refs/heads/main\"\n"))
        for absent in [
            "secret", "token", "credential", "extraheader", "include", "hookspath", "fsmonitor", "worktreeconfig",
            "sshCommand", "name = ", "dat@example.com", "filter", "worktree =",
        ] {
            #expect(!config.lowercased().contains(absent.lowercased()), "\(absent)")
        }
    }

    @Test func pointsASubmodulesGitFolderAtItsWorkTree() {
        let config = GitConfigTemplate.forGuest(.linux, from: [], submoduleWorkTree: "../../../vendor/lib")
        #expect(config.contains("\tworktree = \"../../../vendor/lib\"\n"))
        #expect(config.contains("\trepositoryformatversion = \"0\"\n"))
    }

    @Test func readsGitsZeroEndedList() {
        let entries = GitConfigTemplate.entries(
            fromList: Data("core.bare\nfalse\0remote.a.url\nx\ny\0core.flag\0".utf8))
        #expect(
            entries == [
                GitConfigTemplate.Entry(key: "core.bare", value: "false"),
                GitConfigTemplate.Entry(key: "remote.a.url", value: "x\ny"),
                GitConfigTemplate.Entry(key: "core.flag", value: nil),
            ])
    }
}

@Suite struct WorkspaceTests {
    @Test func takesOnlyPathsInsideTheWorkspace() throws {
        for path in ["a", "src/a.c", "Tài liệu/b", ".github/workflows/ci.yml", ".gitignore", "a.git"] {
            try WorkspacePath.validate(path)
        }
        for path in ["", "/a", "a/../b", "./a", "a//b", "a/", ".git/config", "x/.Git/HEAD", "a\u{0}b"] {
            #expect(throws: WorkspaceError.self, "\(path)") { try WorkspacePath.validate(path) }
        }
        #expect(throws: WorkspaceError.self) { try WorkspacePath.validate(String(repeating: "a", count: 4097)) }
    }

    @Test func putsTheCopyInTheAccountsHome() {
        #expect(WorkspaceRequest.defaultGuestPath(for: .linux, user: "dat", name: "app") == "/home/dat/app")
        #expect(WorkspaceRequest.defaultGuestPath(for: .linux, user: "root", name: "app") == "/root/app")
        #expect(WorkspaceRequest.defaultGuestPath(for: .macOS, user: "dat", name: "app") == "/Users/dat/app")
        #expect(WorkspaceRequest.defaultGuestPath(for: .windows, user: "dat", name: "app") == "C:\\Users\\dat\\app")
        #expect(throws: WorkspaceError.self) { try WorkspaceRequest(folder: "relative").validate() }
        #expect(throws: WorkspaceError.self) {
            try WorkspaceRequest(folder: "/Users/dat/app", guestPath: "relative").validate()
        }
    }

    @Test func reportsReturnPathsLinksExecutablesAndCollisions() {
        let manifest = [
            WorkspaceEntry(path: "a.txt", kind: .file, size: 1, sha256: ""),
            WorkspaceEntry(path: "run.sh", kind: .file, executable: true, size: 1, sha256: ""),
            WorkspaceEntry(path: "gone", kind: .file, size: 1, sha256: ""),
        ]
        let changes = [
            WorkspaceChange(path: "A.txt", change: .added, kind: .file, size: 1, sha256: "x"),
            WorkspaceChange(path: ".mcp.json", change: .modified, kind: .file, size: 1, sha256: "x"),
            WorkspaceChange(path: "run.sh", change: .modified, kind: .file, executable: true, size: 1, sha256: "x"),
            WorkspaceChange(path: "tool", change: .added, kind: .file, executable: true, size: 1, sha256: "x"),
            WorkspaceChange(path: "link", change: .added, kind: .link, target: "../out"),
            WorkspaceChange(path: "gone", change: .deleted, kind: .file),
        ]
        let report = WorkspaceReport.of(
            changes, manifest: manifest, leftOut: [WorkspaceLeftOut(path: "fifo", reason: "a special file")],
            scanned: 9, hooksPath: nil)
        #expect((report.added, report.modified, report.deleted, report.changes) == (3, 2, 1, 6))
        #expect(
            report.returnPaths == [WorkspaceReport.ReturnPath(path: ".mcp.json", group: .agents, change: .modified)])
        #expect(report.links == [WorkspaceReport.Link(path: "link", target: "../out", change: .added)])
        #expect(report.executables == ["run.sh", "tool"])
        #expect(report.collisions == [WorkspaceReport.Collision(paths: ["A.txt", "a.txt"], by: .case)])
        #expect(report.leftOut.map(\.path) == ["fifo"] && report.scanned == 9)
    }
}
