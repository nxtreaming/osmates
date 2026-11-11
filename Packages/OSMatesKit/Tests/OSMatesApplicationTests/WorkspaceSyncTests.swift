import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// A folder of the Mac copied into a machine, and the guest's changes taken back as a patch and a report (ADR-0082).
@Suite(.timeLimit(.minutes(1))) struct WorkspaceSyncTests {
    let store = FakeMachineStore()
    let host = FakeHostFileSystem()
    let git = FakeHostGit()
    let guest = ScriptedGuest()
    let control: FakeMachineControl
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    static let diffs = URL(filePath: "/Users/dat/Library/Application Support/OSMates/Workspaces")
    // OSMates' own folder, away from the folders the tests share and push.
    static let support = URL(filePath: "/fake/Application Support/OSMates")

    init() {
        let guest = guest
        control = FakeMachineControl(
            guest: FakeGuestAgent { command in
                guest.given.withLock { $0.append(command) }
                if command.arguments.contains("workspace") { return guest.changes.withLock { $0 } }
                return GuestCommandResult(exitCode: 0)
            })
        library = .fake(store: store, protecting: [Self.support])
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)),
            workspaceTools: WorkspaceSync.Tools(git: git, host: host, diffs: Self.diffs, silence: .seconds(5)))
    }

    func runningMachine(_ name: String = "dev", system: GuestOperatingSystem = .linux) async throws
        -> MachineConfiguration
    {
        var machine = try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        if system != .linux {
            machine.operatingSystem = system
            machine.processor = ProcessorModel.standard(for: machine.engine)
            machine.display = DisplaySpec(width: 1024, height: 768)
            // Windows' minimum, which a start checks (ADR-0079).
            machine.memorySize = 4 << 30
            try await store.update(machine)
        }
        _ = try await supervisor.startMachine(named: name)
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return machine
    }

    // A work tree at /Users/dat/app: two tracked files, an untracked one git lists, and a git folder with what goes
    // in and what never does.
    func repository(_ top: String = "/Users/dat/app", gitDir: String? = nil) -> GitWorkTree {
        let gitDir = gitDir ?? top + "/.git"
        host[file: top + "/src/a.c"] = Data("int a;\n".utf8)
        host[file: top + "/README.md"] = Data("read me\n".utf8)
        host[file: top + "/notes.txt"] = Data("untracked\n".utf8)
        host[file: top + "/build/out.o"] = Data("ignored".utf8)
        for (name, text) in [
            ("HEAD", "ref: refs/heads/main\n"), ("index", "DIRC"), ("objects/ab/cdef", "blob"),
            ("refs/heads/main", "1234\n"), ("packed-refs", ""), ("hooks/pre-commit", "#!/bin/sh\n"),
            ("info/exclude", "*.tmp\n"), ("logs/HEAD", "clone: from https://token@example.com/a.git\n"),
            ("FETCH_HEAD", "1234 https://token@example.com/a.git\n"), ("config", "[credential]\nhelper = store\n"),
            ("config.worktree", "[core]\nsshCommand = evil\n"), ("modules/lib/config", "[remote]\n"),
        ] {
            host[file: gitDir + "/" + name] = Data(text.utf8)
        }
        let tree = GitWorkTree(top: top, gitDir: gitDir, commonDir: gitDir, commit: "1234", objectFormat: .sha1)
        git.addTree(tree, files: ["README.md", "notes.txt", "src/a.c"])
        git.setConfig(
            [
                GitConfigTemplate.Entry(key: "remote.origin.url", value: "https://dat:token@example.com/a.git"),
                GitConfigTemplate.Entry(key: "credential.helper", value: "store"),
            ], of: gitDir)
        return tree
    }

    func push(
        _ folder: String = "/Users/dat/app", to machine: String = "dev", guestPath: String? = nil,
        replace: Bool = false
    ) async throws -> WorkspaceRecord {
        try await supervisor.pushWorkspace(
            WorkspaceRequest(folder: folder, guestPath: guestPath), to: machine, replace: replace
        ) { _ in }
    }

    func baseline(of machine: MachineConfiguration) -> String {
        String(library.bundle(of: machine).workspaceBaseline.path(percentEncoded: false).dropLast())
    }

    // MARK: - Push

    @Test func pushesTrackedAndUntrackedFilesWithAGitFolderBuiltFromItsAllowlist() async throws {
        let machine = try await runningMachine()
        _ = repository()
        let record = try await push()

        #expect(record.isGitWorkTree && record.files == 3 && record.commit == "1234")
        #expect(record.guestPath == "/home/dat/app")
        let baseline = baseline(of: machine)
        #expect(host[file: baseline + "/src/a.c"] == Data("int a;\n".utf8))
        #expect(host[file: baseline + "/notes.txt"] != nil)
        #expect(host[file: baseline + "/build/out.o"] == nil, "what git ignores stays out")
        let built = try #require(host.gitFolders.first?.plan)
        #expect(built.items.allSatisfy { $0.gitDir == "/Users/dat/app/.git" })
        #expect(
            Set(built.items.map(\.name)) == [
                "HEAD", "index", "packed-refs", "refs", "objects", "info/exclude", "hooks",
            ])
        let config = String(decoding: try #require(built.files[".git/config"]), as: UTF8.self)
        #expect(config.contains("url = \"https://example.com/a.git\"") && !config.contains("token"))
        #expect(!config.contains("credential") && config.contains("filemode = \"true\""))
        #expect(host[file: baseline + "/.git/logs/HEAD"] == nil && host[file: baseline + "/.git/FETCH_HEAD"] == nil)
        #expect(host[file: baseline + "/.git/config.worktree"] == nil)
        #expect(String(decoding: host[file: baseline + "/.git/config"] ?? Data(), as: UTF8.self) == config)

        let unpack = try #require(guest.given.withLock { $0.last })
        #expect(unpack.arguments.prefix(3) == ["tar", "-x", "-f"] && unpack.user == "dat")
        #expect(unpack.arguments.contains(["-C", "/home/dat"]))
        #expect(String(decoding: unpack.standardInput ?? Data(), as: UTF8.self) == "tar of \(baseline) as app")
        #expect(try await library.machine(named: "dev").workspace == record)
    }

    @Test func aLinkedWorkTreeTakesItsCommonFolderOnceItIsNamedBack() async throws {
        _ = try await runningMachine()
        let common = "/Users/dat/main/.git"
        let gitDir = common + "/worktrees/feature"
        _ = repository("/Users/dat/main")
        host[file: gitDir + "/HEAD"] = Data("ref: refs/heads/feature\n".utf8)
        host[file: gitDir + "/index"] = Data("DIRC".utf8)
        host[file: gitDir + "/gitdir"] = Data("/Users/dat/other/.git\n".utf8)
        host[file: "/Users/dat/feature/a.c"] = Data("a\n".utf8)
        git.addTree(GitWorkTree(top: "/Users/dat/feature", gitDir: gitDir, commonDir: common), files: ["a.c"])

        await #expect(throws: ServiceError.self) { _ = try await push("/Users/dat/feature") }
        host[file: gitDir + "/gitdir"] = Data("/Users/dat/feature/.git\n".utf8)
        _ = try await push("/Users/dat/feature")
        let items = try #require(host.gitFolders.last?.plan.items)
        #expect(items.contains(GitFolderPlan.Item(gitDir: gitDir, name: "HEAD", destination: ".git/HEAD")))
        #expect(items.contains(GitFolderPlan.Item(gitDir: common, name: "objects", destination: ".git/objects")))
        #expect(!items.contains { $0.gitDir == common && $0.name == "HEAD" })
    }

    @Test func aSubmodulesGitFolderGoesUnderModulesWithItsWorkTree() async throws {
        _ = try await runningMachine()
        var tree = repository()
        let module = "/Users/dat/app/.git/modules/vendor/lib"
        host[file: module + "/HEAD"] = Data("1234\n".utf8)
        host[file: module + "/objects/12/34"] = Data("blob".utf8)
        tree.submodules = [GitSubmodule(path: "vendor/lib", gitDir: module)]
        git.addTree(tree, files: ["README.md", "notes.txt", "src/a.c"])

        _ = try await push()
        let plan = try #require(host.gitFolders.last?.plan)
        #expect(
            plan.items.contains(
                GitFolderPlan.Item(gitDir: module, name: "objects", destination: ".git/modules/vendor/lib/objects")))
        let config = String(decoding: try #require(plan.files[".git/modules/vendor/lib/config"]), as: UTF8.self)
        #expect(config.contains("worktree = \"../../../../vendor/lib\""))
        #expect(plan.files["vendor/lib/.git"] == Data("gitdir: ../../.git/modules/vendor/lib\n".utf8))
    }

    @Test func alternatesPushWithoutHistoryAndSayWhy() async throws {
        _ = try await runningMachine()
        var tree = repository()
        tree.hasAlternates = true
        git.addTree(tree, files: ["README.md"])
        let record = try await push()
        #expect(record.historyLeftOut?.contains("alternates") == true)
        let plan = try #require(host.gitFolders.last?.plan)
        #expect(!plan.items.contains { $0.name == "objects" })
        #expect(plan.files[".git/HEAD"] == Data("ref: refs/heads/main\n".utf8))
    }

    // git refuses an index whose split part is missing.
    @Test func aSplitIndexTakesItsSharedPart() async throws {
        _ = try await runningMachine()
        _ = repository()
        host[file: "/Users/dat/app/.git/sharedindex.0123abcd"] = Data("DIRC".utf8)
        _ = try await push()
        let plan = try #require(host.gitFolders.last?.plan)
        #expect(
            plan.items.contains(
                GitFolderPlan.Item(
                    gitDir: "/Users/dat/app/.git", name: "sharedindex.0123abcd",
                    destination: ".git/sharedindex.0123abcd")))
    }

    @Test func refusesAFolderAGuestCanWriteOrThatHoldsTheLibrary() async throws {
        _ = try await runningMachine()
        let other = try await supervisor.createMachine(
            MachineRequest(name: "other", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = repository()
        for share in ["/Users/dat/app", "/Users/dat", "/Users/dat/app/src"] {
            _ = try await supervisor.change(
                .share(SharedFolder(name: "work", folder: URL(filePath: share))), of: other.name)
            await #expect(throws: ServiceError.self, "\(share)") { _ = try await push() }
        }
        _ = try await supervisor.change(
            .share(SharedFolder(name: "work", folder: URL(filePath: "/Users/dat"), readOnly: true)), of: other.name)
        _ = try await push()
        #expect(try await library.machine(named: "dev").workspace != nil, "a read-only share is no way back")

        // A git folder elsewhere that a guest can write could run anything on the Mac.
        _ = try await supervisor.change(
            .share(SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/repos"))), of: other.name)
        _ = repository("/Users/dat/elsewhere", gitDir: "/Users/dat/repos/elsewhere.git")
        await #expect {
            _ = try await push("/Users/dat/elsewhere", replace: true)
        } throws: { error in
            "\(error)".contains("git folder") && "\(error)".contains("other")
        }

        for folder in ["/fake/Machines", "/fake", "/fake/Images/debian"] {
            host.addFolder(folder)
            await #expect(throws: ServiceError.self, "\(folder)") { _ = try await push(folder, replace: true) }
        }
    }

    // The audit trail is one of OSMates' own folders, which no workspace takes in (ADR-0098 point 12).
    @Test func refusesThePushOfTheAuditFolder() async throws {
        _ = try await runningMachine()
        let audit = Self.support.appending(path: "Audit").path(percentEncoded: false)
        host.addFolder(audit)
        await #expect {
            _ = try await push(audit)
        } throws: { error in
            "\(error)".contains("OSMates' own folders")
        }

        host.firmlink("/fake", to: "/System/Volumes/Data/fake")
        let throughData = "/System/Volumes/Data" + audit
        host.addFolder(throughData)
        await #expect {
            _ = try await push(throughData)
        } throws: { error in
            "\(error)".contains("OSMates' own folders")
        }
    }

    @Test func refusesAFolderBelowItsTopAGuestPathInUseAndAWorkTreeWithoutGit() async throws {
        _ = try await runningMachine()
        _ = repository()
        await #expect {
            _ = try await push("/Users/dat/app/src")
        } throws: { error in
            "\(error)".contains("/Users/dat/app")
        }

        let busy = FakeMachineControl(
            guest: FakeGuestAgent { command in
                command.arguments.first == "/bin/sh" ? GuestCommandResult(exitCode: 1) : GuestCommandResult(exitCode: 0)
            })
        let full = try await supervisor.createMachine(
            MachineRequest(name: "full", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "full")
        _ = try await supervisor.checkIn(full.id, worker: 8, control: busy)
        try await supervisor.report(.running, detail: nil, for: full.id)
        await #expect(
            throws: ServiceError.workspaceRefused("/srv/app is not empty in full; push it to another path.")
        ) {
            _ = try await push(to: "full", guestPath: "/srv/app")
        }

        git.isAvailable = false
        await #expect(throws: ServiceError.gitUnavailable) { _ = try await push() }
        #expect(ServiceError.gitUnavailable.description.contains("xcode-select --install"))
    }

    @Test func pushesAPlainFolderWhole() async throws {
        let machine = try await runningMachine()
        host[file: "/Users/dat/notes/a.txt"] = Data("a".utf8)
        host[file: "/Users/dat/notes/sub/b.txt"] = Data("b".utf8)
        host.addLink("/Users/dat/notes/link", to: "a.txt")
        host.addSpecialFile("/Users/dat/notes/fifo")
        let record = try await push("/Users/dat/notes")
        #expect(!record.isGitWorkTree && record.files == 3 && host.gitFolders.isEmpty)
        #expect(record.leftOut.map(\.path) == ["fifo"])
        #expect(host[file: baseline(of: machine) + "/sub/b.txt"] == Data("b".utf8))
    }

    // The path check's own reason, without Windows PowerShell's CLIXML records around it.
    @Test func aWindowsPathCheckThatFailsSaysWhyWithoutPowerShellsRecords() async throws {
        let objs = #"<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">"#
        let stderr =
            "#< CLIXML\r\n" + objs + #"<Obj S="progress" RefId="0"><MS><S N="Activity">Preparing</S></MS></Obj>"#
            + #"<S S="Error">Get-Item : Access is denied._x000D__x000A_</S></Objs>"#
        let failing = FakeMachineControl(
            guest: FakeGuestAgent { command in
                guard command.arguments.first == "powershell.exe" else { return GuestCommandResult(exitCode: 0) }
                return GuestCommandResult(exitCode: 3, standardError: Data(stderr.utf8))
            })
        var machine = try await supervisor.createMachine(
            MachineRequest(name: "locked", image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        machine.operatingSystem = .windows
        machine.processor = ProcessorModel.standard(for: machine.engine)
        machine.display = DisplaySpec(width: 1024, height: 768)
        try await store.update(machine)
        _ = try await supervisor.startMachine(named: "locked")
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: failing)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        host[file: "/Users/dat/notes/a.txt"] = Data("a".utf8)
        await #expect(
            throws: ServiceError.guestRequestFailed(
                "Could not look at C:\\srv\\notes in locked: Get-Item : Access is denied.")
        ) {
            _ = try await push("/Users/dat/notes", to: "locked", guestPath: "C:\\srv\\notes")
        }
    }

    @Test func windowsUnpacksWithTheAgentLinksAsFilesOwnedByTheAccount() async throws {
        _ = try await runningMachine("win", system: .windows)
        host[file: "/Users/dat/notes/a.txt"] = Data("a".utf8)
        let record = try await push("/Users/dat/notes", to: "win")
        #expect(record.guestPath == "C:\\Users\\dat\\notes")
        let unpack = try #require(guest.given.withLock { $0.last })
        #expect(
            unpack.arguments == [
                "osmates-agent", "archive", "extract", "--links-as-files", "--owner", "dat", "C:\\Users\\dat",
            ])
    }

    // An imported machine's account is empty until its agent names one: a push names its folder and no owner
    // (ADR-0117).
    @Test func windowsWithoutAnAccountPushesWithoutAnOwner() async throws {
        var machine = try await runningMachine("win", system: .windows)
        machine.account.user = ""
        try await store.update(machine)
        host[file: "/Users/dat/notes/a.txt"] = Data("a".utf8)
        await #expect(
            throws: ServiceError.invalidInput("Name the folder in Windows: the machine has no account name yet.")
        ) {
            _ = try await push("/Users/dat/notes", to: "win")
        }
        _ = try await push("/Users/dat/notes", to: "win", guestPath: "C:\\Work\\notes")
        let unpack = try #require(guest.given.withLock { $0.last })
        #expect(unpack.arguments == ["osmates-agent", "archive", "extract", "--links-as-files", "C:\\Work"])
    }

    // MARK: - Diff

    static func record(_ fields: [String: Any]) -> Data {
        let json = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        return Data(withUnsafeBytes(of: UInt32(json.count).bigEndian, Array.init)) + json
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func file(_ path: String, _ change: String, _ text: String, executable: Bool = false) -> Data {
        let body = Data(text.utf8)
        return record([
            "path": path, "change": change, "kind": "file", "executable": executable, "size": body.count,
            "sha256": sha256(body),
        ]) + body
    }

    @Test func writesThePatchAndTheReportFromTheGuestsStream() async throws {
        let machine = try await runningMachine()
        _ = repository()
        _ = try await push()
        guest.changes.withLock {
            $0 = GuestCommandResult(
                exitCode: 0,
                standardOutput: Self.file("src/a.c", "modified", "int a = 1;\n")
                    + Self.file(".mcp.json", "added", "{}\n")
                    + Self.record(["path": "README.md", "change": "deleted", "kind": "file", "size": 0])
                    + Self.record(["leftOut": "node_modules", "reason": "a repository of its own"])
                    + Self.record(["end": true, "scanned": 7]))
        }
        let output = "/Users/dat/out/app.patch"
        git.excludes = "*.log\n"
        let result = try await supervisor.diffWorkspace(of: "dev", output: output) { _ in }

        #expect(git.calls.contains("excludes /Users/dat/app"), "git resolves the excludes in the tree")
        let program = try #require(guest.given.withLock { $0.last })
        #expect(program.arguments == ["/usr/local/bin/osmates-agent", "workspace", "changes", "/home/dat/app"])
        let input = String(decoding: program.standardInput ?? Data(), as: UTF8.self).split(separator: "\n")
        #expect(input.count == 4 && input[0].contains("\"ignores\":true"), "the settings, then the manifest")

        let patch = String(decoding: try #require(host[file: output]), as: UTF8.self)
        #expect(result.patchPath == output && result.patchBytes == UInt64(patch.utf8.count))
        #expect(patch.contains("diff --git a/.mcp.json b/.mcp.json\nnew file mode 100644\n"))
        #expect(patch.contains("-int a;\n+int a = 1;\n"))
        #expect(patch.contains("diff --git a/README.md b/README.md\ndeleted file mode 100644\n"))
        let blob = FakeHostGit.blobName(of: Array("int a = 1;\n".utf8), format: .sha1)
        #expect(patch.contains("..\(blob) 100644\n"))
        #expect(result.reportPath == "/Users/dat/out/app.json" && host[file: result.reportPath] != nil)
        #expect(host.fromGuest.isEmpty, "the patch and the report are OSMates' own files (ADR-0129)")
        #expect(result.report.returnPaths.map(\.path) == [".mcp.json"])
        #expect(result.report.leftOut.map(\.path) == ["node_modules"] && result.report.scanned == 7)
        let stored = Self.sha256(Data("int a = 1;\n".utf8))
        #expect(host.moved.contains { $0.to.hasSuffix("/workspace/returned/\(stored)") }, "bodies by their digest")
        let updated = try await library.machine(named: "dev")
        #expect(updated.workspace?.lastDiff?.patchPath == output && updated.workspace?.lastDiff?.changes == 3)
        #expect(
            try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).contains {
                if case .workspaceDiffTaken(output, 3, 1, false) = $0.kind { true } else { false }
            })
    }

    // git apply refuses the whole patch over one such name.
    @Test func leavesOutNamesGitApplyRefuses() async throws {
        _ = try await runningMachine()
        _ = repository()
        _ = try await push()
        guest.changes.withLock {
            $0 = GuestCommandResult(
                exitCode: 0,
                standardOutput: Self.file("git~1", "added", "x\n") + Self.file("src/.git ", "added", "y\n")
                    + Self.record(["path": ".gitmodules", "change": "added", "kind": "link", "size": 1, "target": "a"])
                    + Self.file("ok.txt", "added", "z\n") + Self.record(["end": true, "scanned": 4]))
        }
        let result = try await supervisor.diffWorkspace(of: "dev", output: "/Users/dat/out/r.patch") { _ in }
        #expect(result.report.files.map(\.path) == ["ok.txt"])
        #expect(Set(result.report.leftOut.map(\.path)) == ["git~1", "src/.git ", ".gitmodules"])
        let patch = String(decoding: try #require(host[file: result.patchPath]), as: UTF8.self)
        #expect(!patch.contains("git~1") && patch.contains("b/ok.txt"))
    }

    @Test func refusesABodyThatIsNotItsDigest() async throws {
        _ = try await runningMachine()
        _ = repository()
        _ = try await push()
        let body = Data("x".utf8)
        guest.changes.withLock {
            $0 = GuestCommandResult(
                exitCode: 0,
                standardOutput: Self.record([
                    "path": "a", "change": "added", "kind": "file", "size": 1,
                    "sha256": Self.sha256(Data("y".utf8)),
                ]) + body + Self.record(["end": true, "scanned": 1]))
        }
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.diffWorkspace(of: "dev", output: "/Users/dat/out/a.patch") { _ in }
        }
        #expect(host[file: "/Users/dat/out/a.patch"] == nil)
    }

    @Test func aMissingGuestCopyFailsWithItsReason() async throws {
        _ = try await runningMachine()
        _ = repository()
        _ = try await push()
        guest.changes.withLock {
            $0 = GuestCommandResult(exitCode: 1, standardError: Data("the workspace at /home/dat/app is gone".utf8))
        }
        await #expect {
            _ = try await supervisor.diffWorkspace(of: "dev", output: "/Users/dat/out/a.patch") { _ in }
        } throws: { error in
            "\(error)".contains("is gone")
        }
        #expect(host[file: "/Users/dat/out/a.patch"] == nil)
    }

    @Test func aCancelledDiffWritesNothing() async throws {
        _ = try await runningMachine()
        _ = repository()
        _ = try await push()
        control.guest.endless = ["/usr/local/bin/osmates-agent"]
        let diff = Task { try await supervisor.diffWorkspace(of: "dev", output: "/Users/dat/out/c.patch") { _ in } }
        let deadline = ContinuousClock.now + .seconds(10)
        while !guest.given.withLock({ $0.contains { $0.arguments.contains("workspace") } }),
            control.guest.startedProcesses.count < 3, ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        diff.cancel()
        _ = await diff.result
        #expect(host[file: "/Users/dat/out/c.patch"] == nil)
        #expect(try await library.machine(named: "dev").workspace?.lastDiff == nil, "the workspace stays")
    }

    // A snapshot the machine had when the copy went in, even one of the same second, is from before it.
    @Test func aRevertToBeforeThePushForgetsTheWorkspace() async throws {
        let machine = try await runningMachine()
        _ = repository()
        try await store.commitSnapshot(
            SnapshotRecord(name: "old", createdAt: .now, includesMemory: false, hardware: machine.hardware),
            screen: nil, of: machine.id)
        _ = try await push()
        try await store.commitSnapshot(
            SnapshotRecord(name: "later", createdAt: .now, includesMemory: false, hardware: machine.hardware),
            screen: nil, of: machine.id)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        _ = try await supervisor.revert("dev", to: "later")
        #expect(try await library.machine(named: "dev").workspace != nil)
        _ = try await supervisor.revert("dev", to: "old")
        #expect(try await library.machine(named: "dev").workspace == nil)
        #expect(
            host.removed.contains(
                String(library.bundle(of: machine).workspaceFolder.path(percentEncoded: false).dropLast())))
    }
}

// What the guest's `osmates-agent workspace changes` writes, and the commands it was given.
final class ScriptedGuest: Sendable {
    let changes = Mutex(GuestCommandResult(exitCode: 0))
    // Answers to the next lists, before `changes`.
    let next = Mutex<[GuestCommandResult]>([])
    let given = Mutex<[GuestCommand]>([])

    func list() -> GuestCommandResult {
        next.withLock { $0.isEmpty ? nil : $0.removeFirst() } ?? changes.withLock { $0 }
    }
}
