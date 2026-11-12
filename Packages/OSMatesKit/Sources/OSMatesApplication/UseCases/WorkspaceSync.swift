import Foundation
import OSMatesDomain

// A folder of the Mac copied into a running machine, and the copy's changes taken back as a git patch and a report
// (ADR-0082). The guest is untrusted, and the Mac's git only reads the person's own repository.
public struct WorkspaceSync: Sendable {
    public typealias Progress = @Sendable (JobProgress) async -> Void

    public struct Tools: Sendable {
        public var git: any HostGit
        public var host: any HostFileSystem
        // Where a diff goes that no output names, a folder per machine.
        public var diffs: URL
        // How long the agent's list of changes may send nothing before the diff fails.
        public var silence: Duration

        public init(git: any HostGit, host: any HostFileSystem, diffs: URL, silence: Duration = .seconds(60)) {
            self.git = git
            self.host = host
            self.diffs = diffs
            self.silence = silence
        }
    }

    private let service: any VirtualMachineService
    private let library: MachineLibrary
    private let tools: Tools

    public init(service: any VirtualMachineService, library: MachineLibrary, tools: Tools) {
        self.service = service
        self.library = library
        self.tools = tools
    }

    public var diffs: URL { tools.diffs }

    private var git: any HostGit { tools.git }
    private var host: any HostFileSystem { tools.host }

    // MARK: - Push

    public func push(
        _ request: WorkspaceRequest, to machine: MachineConfiguration, in id: VirtualMachineID, replace: Bool,
        progress: @escaping Progress
    ) async throws -> WorkspaceRecord {
        do {
            try request.validate()
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        if let current = machine.workspace, !replace {
            throw ServiceError.workspaceRefused(
                "\(machine.name) has a workspace from \(current.folder) at \(current.guestPath); take its diff, or "
                    + "push it again replacing what is there.")
        }
        let folder = URL(filePath: request.folder).standardizedFileURL.path(percentEncoded: false)
        guard host.status(of: folder)?.kind == .folder else {
            throw ServiceError.workspaceRefused("\(folder) is not a folder on this Mac.")
        }
        try await refuseReachable(folder, as: "The folder")
        let tree = try await workTree(at: folder)
        if let tree {
            try await refuseReachable(tree.gitDir, as: "Its git folder")
            try await refuseReachable(tree.commonDir, as: "Its common git folder")
            if tree.isLinked {
                try checkNamedBack(tree)
            }
        }
        let name = URL(filePath: folder).lastPathComponent
        // An imported machine has no account name until its agent reports a signed-in user (ADR-0117).
        if request.guestPath == nil, machine.account.user.isEmpty {
            throw ServiceError.invalidInput("Name the folder in Windows: the machine has no account name yet.")
        }
        let guestPath =
            request.guestPath
            ?? WorkspaceRequest.defaultGuestPath(for: machine.operatingSystem, user: machine.account.user, name: name)
        try await checkGuestPath(guestPath, of: machine, in: id)

        await progress(JobProgress(message: "Copying \(host: folder) for \(host: machine.name)"))
        let bundle = library.bundle(of: machine)
        let baseline = Self.path(bundle.workspaceBaseline)
        try? host.remove(Self.path(bundle.workspaceFolder))
        if machine.workspace != nil {
            try await library.recordWorkspace(nil, of: machine)
        }
        let cloned: ClonedTree
        var historyLeftOut: String?
        do {
            try host.makeFolder(Self.path(bundle.workspaceFolder))
            if let tree {
                let files = try await git.listFiles(tree)
                cloned = try host.cloneTree(files, from: folder, into: baseline)
                let (plan, leftOut) = try await gitFolderPlan(for: tree, system: machine.operatingSystem)
                historyLeftOut = leftOut
                try host.cloneGitFolder(plan, into: baseline)
            } else {
                cloned = try host.cloneTree(nil, from: folder, into: baseline)
            }
            try await writeManifest(cloned.entries, to: Self.path(bundle.workspaceManifest))
        } catch {
            try? host.remove(Self.path(bundle.workspaceFolder))
            throw error
        }

        await progress(JobProgress(message: "Copying \(host: folder) into \(host: machine.name) at \(host: guestPath)"))
        do {
            try await send(baseline, to: guestPath, of: machine, in: id, progress: progress)
        } catch {
            try? host.remove(Self.path(bundle.workspaceFolder))
            throw error
        }
        let record = WorkspaceRecord(
            folder: folder, guestPath: guestPath, isGitWorkTree: tree != nil, historyLeftOut: historyLeftOut,
            commit: tree?.commit, objectFormat: tree?.objectFormat ?? .sha1,
            hooksPath: tree.flatMap { hooksPath(of: $0) },
            snapshotsBefore: try await library.snapshots(of: machine).map(\.id), files: cloned.entries.count,
            bytes: cloned.bytes, leftOut: cloned.leftOut)
        try await library.recordWorkspace(record, of: machine)
        return record
    }

    // Git is run on the folder only once it is known to be the person's, and refuses a tree without it.
    private func workTree(at folder: String) async throws -> GitWorkTree? {
        let tree: GitWorkTree?
        do {
            tree = try await git.workTree(at: folder)
        } catch ServiceError.gitUnavailable {
            guard host.status(of: folder + "/.git") == nil else { throw ServiceError.gitUnavailable }
            return nil
        }
        guard let tree else { return nil }
        let top = URL(filePath: tree.top).standardizedFileURL.path(percentEncoded: false)
        guard SharedFolder.components(of: top) == SharedFolder.components(of: folder) || top == folder else {
            throw ServiceError.workspaceRefused(
                "\(folder) is inside the git work tree at \(tree.top); push the top of the tree.")
        }
        return tree
    }

    // The Mac's git would read what a guest wrote through a share; OSMates' own folders hold every disk and the audit
    // trail.
    private func refuseReachable(_ path: String, as subject: String) async throws {
        let url = URL(filePath: path).standardizedFileURL
        let onVolume = URL(filePath: host.volumePath(url.path(percentEncoded: false)))
        func reaches(_ folder: URL) -> Bool {
            SharedFolder.overlap(onVolume, URL(filePath: host.volumePath(folder.path(percentEncoded: false))))
        }
        for protected in library.protectedFolders where reaches(protected) {
            throw ServiceError.workspaceRefused(
                "\(subject), \(url.path(percentEncoded: false)), holds or is inside OSMates' own folders; push another "
                    + "folder.")
        }
        for machine in try await library.machines() {
            for share in machine.shares where !share.readOnly && reaches(share.folder) {
                throw ServiceError.workspaceRefused(
                    "\(subject), \(url.path(percentEncoded: false)), is, holds or is inside share \(share.name) of "
                        + "\(machine.name), which its guest can write; make the share read-only, or push another "
                        + "checkout.")
            }
        }
    }

    // A `.git` file can point at any repository: a linked tree's git folder in `worktrees/` must name it back.
    private func checkNamedBack(_ tree: GitWorkTree) throws {
        let worktrees = URL(filePath: tree.commonDir).appending(path: "worktrees").standardizedFileURL
        let gitDir = URL(filePath: tree.gitDir).standardizedFileURL
        let named = try? host.read(gitDir.appending(path: "gitdir").path(percentEncoded: false), limit: 4096)
        let expected = URL(filePath: tree.top).appending(path: ".git").standardizedFileURL.path(percentEncoded: false)
        let given = named.map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard
            SharedFolder.components(of: Self.path(gitDir.deletingLastPathComponent()))
                == SharedFolder.components(of: Self.path(worktrees)),
            let given,
            SharedFolder.components(of: Self.path(URL(filePath: given).standardizedFileURL))
                == SharedFolder.components(of: expected)
        else {
            throw ServiceError.workspaceRefused(
                "\(tree.top) is a linked work tree whose common git folder \(tree.commonDir) does not name it back; "
                    + "push the main work tree.")
        }
    }

    // core.hooksPath inside the tree, relative to its top, which the report counts as hooks.
    private func hooksPath(of tree: GitWorkTree) -> String? {
        guard let configured = tree.hooksPath, !configured.isEmpty else { return nil }
        let absolute =
            configured.hasPrefix("/")
            ? URL(filePath: configured) : URL(filePath: tree.top).appending(path: configured)
        guard let top = SharedFolder.components(of: URL(filePath: tree.top).standardizedFileURL.path()),
            let hooks = SharedFolder.components(of: absolute.standardizedFileURL.path()),
            hooks.count > top.count, Array(hooks.prefix(top.count)) == top
        else { return nil }
        return hooks.dropFirst(top.count).joined(separator: "/")
    }

    // Only what git needs, and a config of OSMates' own (ADR-0082 point 6); returns why history stays out, if it does.
    func gitFolderPlan(for tree: GitWorkTree, system: GuestOperatingSystem) async throws -> (GitFolderPlan, String?) {
        var plan = GitFolderPlan()
        var historyLeftOut: String?
        if tree.hasAlternates {
            historyLeftOut =
                "the repository borrows objects from another through objects/info/alternates, so the guest's git "
                + "starts without history"
            let head = (try? host.read(tree.gitDir + "/HEAD", limit: 4096)).map { String(decoding: $0, as: UTF8.self) }
            let branch = head.flatMap { $0.hasPrefix("ref: refs/heads/") ? $0 : nil } ?? "ref: refs/heads/main\n"
            plan.files[".git/HEAD"] = Data(branch.utf8)
            add(["info/exclude", "hooks"], from: tree.commonDir, to: ".git", in: &plan)
        } else {
            add(ownItems(of: tree.gitDir), from: tree.gitDir, to: ".git", in: &plan)
            add(Self.sharedItems, from: tree.commonDir, to: ".git", in: &plan)
        }
        plan.folders += Self.skeleton.map { ".git/" + $0 }
        plan.files[".git/config"] = Data(
            GitConfigTemplate.forGuest(system, from: try await git.localConfig(gitDir: tree.commonDir)).utf8)
        let modules = URL(filePath: tree.commonDir).appending(path: "modules").standardizedFileURL
        for submodule in tree.submodules {
            let gitDir = URL(filePath: submodule.gitDir).standardizedFileURL
            let name: String
            if let inside = SharedFolder.components(of: gitDir.path(percentEncoded: false)),
                let base = SharedFolder.components(of: modules.path(percentEncoded: false)),
                inside.count > base.count, Array(inside.prefix(base.count)) == base
            {
                name = inside.dropFirst(base.count).joined(separator: "/")
            } else {
                name = submodule.path
            }
            let destination = ".git/modules/" + name
            add(ownItems(of: submodule.gitDir) + Self.sharedItems, from: submodule.gitDir, to: destination, in: &plan)
            plan.folders += Self.skeleton.map { destination + "/" + $0 }
            let up = { (path: String) in String(repeating: "../", count: path.split(separator: "/").count) }
            plan.files[destination + "/config"] = Data(
                GitConfigTemplate.forGuest(
                    system, from: try await git.localConfig(gitDir: submodule.gitDir),
                    submoduleWorkTree: up(destination) + submodule.path
                ).utf8)
            plan.files[submodule.path + "/.git"] = Data("gitdir: \(up(submodule.path))\(destination)\n".utf8)
        }
        return (plan, historyLeftOut)
    }

    // A split index's shared part sits beside the index, and git refuses the index without it.
    private func ownItems(of gitDir: String) -> [String] {
        ["HEAD", "index"] + ((try? host.contents(of: gitDir)) ?? []).filter { $0.hasPrefix("sharedindex.") }.sorted()
    }

    // What git needs of a repository that the items may leave out.
    static let skeleton = ["objects", "refs/heads", "refs/tags"]
    static let sharedItems = ["packed-refs", "shallow", "refs", "reftable", "objects", "info/exclude", "hooks"]

    private func add(_ names: [String], from gitDir: String, to destination: String, in plan: inout GitFolderPlan) {
        for name in names where host.status(of: gitDir + "/" + name) != nil {
            plan.items.append(GitFolderPlan.Item(gitDir: gitDir, name: name, destination: destination + "/" + name))
        }
    }

    // A guest path that exists must be an empty folder: the copy never goes over the guest's files.
    private func checkGuestPath(_ path: String, of machine: MachineConfiguration, in id: VirtualMachineID)
        async throws
    {
        let command: GuestCommand
        if machine.operatingSystem == .windows {
            command = GuestCommand(
                GuestCommand.powerShell(Self.windowsPathCheck), standardInput: Data((path + "\n").utf8))
        } else {
            command = GuestCommand(["/bin/sh", "-c", Self.unixPathCheck, "sh", path])
        }
        let result = try await service.run(command, in: id, machine: machine.name)
        switch result.exitCode {
        case 0: return
        case 1:
            throw ServiceError.workspaceRefused(
                "\(path) is not empty in \(machine.name); push it to another path.")
        case 2:
            throw ServiceError.workspaceRefused(
                "\(path) is in \(machine.name) and not a folder; push it to another path.")
        default:
            let said =
                machine.operatingSystem == .windows
                ? PowerShellStandardError.text(of: result.standardError)
                : String(decoding: result.standardError, as: UTF8.self)
            throw ServiceError.guestRequestFailed(
                "Could not look at \(path) in \(machine.name): "
                    + GuestText.printable(said).trimmingCharacters(in: .whitespaces))
        }
    }

    static let unixPathCheck = """
        if [ ! -e "$1" ] && [ ! -L "$1" ]; then exit 0; fi
        if [ -L "$1" ] || [ ! -d "$1" ]; then exit 2; fi
        if [ -n "$(ls -A -- "$1")" ]; then exit 1; fi
        exit 0
        """

    // Windows PowerShell decodes [Console]::In in the console's code page, which is no UTF-8.
    static let windowsPathCheck = """
        $reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), (New-Object Text.UTF8Encoding $false))
        $path = $reader.ReadLine()
        if (-not (Test-Path -LiteralPath $path)) { exit 0 }
        $item = Get-Item -LiteralPath $path -Force
        if (-not $item.PSIsContainer -or $item.LinkType) { exit 2 }
        if (Get-ChildItem -LiteralPath $path -Force | Select-Object -First 1) { exit 1 }
        exit 0
        """

    private func writeManifest(_ entries: [WorkspaceEntry], to path: String) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try await write(try encoder.encode(entries), to: path)
    }

    private func write(_ data: Data, to path: String) async throws {
        let sink = try host.createFile(path)
        do {
            try await sink.write(data)
            _ = try await sink.finish()
        } catch {
            await sink.cancel()
            throw error
        }
    }

    private func readManifest(_ path: String) throws -> [WorkspaceEntry] {
        do {
            return try JSONDecoder().decode(
                [WorkspaceEntry].self, from: Data(host.read(path, limit: 1 << 30)))
        } catch {
            throw ServiceError.storageFailed("The workspace's manifest at \(path) cannot be read: \(error)")
        }
    }

    // Windows unpacks with the agent's archive, links as files holding their target as Git for Windows has them.
    private func send(
        _ baseline: String, to guestPath: String, of machine: MachineConfiguration, in id: VirtualMachineID,
        progress: @escaping Progress
    ) async throws {
        let name = GuestFile.lastComponent(of: guestPath)
        let parent = GuestFile.parent(of: guestPath)
        let archive = try host.archive(baseline, as: name)
        let request: GuestProcessRequest
        if machine.operatingSystem == .windows {
            // An imported machine's account is empty until its agent reports one; the files then keep the folder's
            // inherited access (ADR-0117).
            let owner = machine.account.user.isEmpty ? [] : ["--owner", machine.account.user]
            request = GuestProcessRequest(
                [GuestAgentPackage.program(for: .windows), "archive", "extract", "--links-as-files"] + owner + [parent],
                takesInput: true)
        } else {
            request = GuestProcessRequest(
                FileTransfers.tar(["-x", "-f", "-", "-C", parent], windows: false), user: machine.account.user,
                takesInput: true)
        }
        let channel: FollowedProcess
        do {
            channel = try await service.startFollowing(request, in: id, machine: machine.name)
        } catch {
            await archive.cancel()
            throw error
        }
        _ = try await GuestArchiveStream.send(
            archive, to: channel, failure: "The guest could not unpack the workspace"
        ) { sent in
            await progress(JobProgress(message: "Copying the workspace into \(host: machine.name): \(sent) bytes"))
        }
    }

    // MARK: - Diff

    public func defaultOutput(for machine: MachineConfiguration, at date: Date = .now) -> String {
        tools.diffs.appending(path: machine.name)
            .appending(path: WorkspaceDiffResult.defaultName(for: machine.name, at: date)).path(percentEncoded: false)
    }

    // A cancelled diff writes nothing, and the workspace stays.
    public func diff(
        of machine: MachineConfiguration, in id: VirtualMachineID, output: String?, progress: @escaping Progress
    ) async throws -> WorkspaceDiffResult {
        let machine = try await library.machines().first { $0.id == machine.id } ?? machine
        guard let record = machine.workspace else { throw ServiceError.noWorkspace(machine.name) }
        let bundle = library.bundle(of: machine)
        let manifest = try readManifest(Self.path(bundle.workspaceManifest))
        let returned = Self.path(bundle.workspaceReturned)
        try? host.remove(returned)
        try host.makeFolder(returned)
        defer { try? host.remove(returned) }

        await progress(
            JobProgress(message: "Listing the changes of \(host: record.guestPath) in \(host: machine.name)"))
        let listed = try await listChanges(of: record, manifest: manifest, machine: machine, in: id, into: returned)

        let byPath = Dictionary(manifest.map { (Array($0.path.utf8), $0) }, uniquingKeysWith: { first, _ in first })
        var changes: [WorkspaceChange] = []
        var leftOut = listed.leftOut
        for change in listed.changes {
            let isLink = change.kind == .link || byPath[Array(change.path.utf8)]?.kind == .link
            if GitApplyPath.accepts(change.path, isLink: isLink) {
                changes.append(change)
            } else {
                leftOut.append(
                    WorkspaceLeftOut(
                        path: change.path, reason: "a name git apply refuses, such as another spelling of .git"))
            }
        }
        let path = output ?? defaultOutput(for: machine)
        await progress(JobProgress(message: "Writing the patch of \(changes.count) changes to \(host: path)"))
        try host.makeFolder(Self.path(URL(filePath: path).deletingLastPathComponent()))
        let sink = try host.createFile(path)
        var written: UInt64 = 0
        do {
            for change in changes {
                try Task.checkCancellation()
                let file = try patchFile(
                    for: change, old: byPath[Array(change.path.utf8)], baseline: bundle.workspaceBaseline,
                    returned: returned, format: record.objectFormat)
                let section = try GitPatch.section(file, format: record.objectFormat)
                try await sink.write(Data(section))
                written += UInt64(section.count)
            }
            _ = try await sink.finish()
        } catch {
            await sink.cancel()
            throw error
        }
        let report = WorkspaceReport.of(
            changes, manifest: manifest, leftOut: leftOut, scanned: listed.scanned, hooksPath: record.hooksPath)
        let reportPath = Self.reportPath(for: path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try await write(try encoder.encode(report), to: reportPath)
        let summary = WorkspaceDiffSummary(
            patchPath: path, changes: report.changes, returnPaths: report.returnPaths.count)
        try await library.updateWorkspace(record.id, of: machine) { current in
            current.lastDiff = summary
            current.outstanding = nil
        }
        return WorkspaceDiffResult(patchPath: path, patchBytes: written, reportPath: reportPath, report: report)
    }

    static func reportPath(for patch: String) -> String {
        let url = URL(filePath: patch)
        return (url.pathExtension == "patch" ? url.deletingPathExtension() : url).appendingPathExtension("json")
            .path(percentEncoded: false)
    }

    struct ListedChanges {
        var changes: [WorkspaceChange]
        var leftOut: [WorkspaceLeftOut]
        var scanned: Int
    }

    // Each changed file's bytes land in `returned` by their SHA-256, which is checked.
    private func listChanges(
        of record: WorkspaceRecord, manifest: [WorkspaceEntry], machine: MachineConfiguration,
        in id: VirtualMachineID, into returned: String
    ) async throws -> ListedChanges {
        let excludes = record.isGitWorkTree ? (try? await git.excludes(of: record.folder)) ?? "" : ""
        let input = try Self.input(manifest: manifest, excludes: excludes, ignores: record.isGitWorkTree)
        // The program and the agent both have `silence` to say something; a stop keeps the machine past it.
        let channel = try await service.startFollowing(
            GuestProcessRequest(
                [GuestAgentPackage.program(for: machine.operatingSystem), "workspace", "changes", record.guestPath],
                takesInput: true),
            in: id, machine: machine.name,
            rule: GuestWait(stall: tools.silence, cap: tools.silence, kind: .following))
        let collector = ChangeCollector(host: host, returned: returned)
        let watch = SilenceWatch()
        let silence = tools.silence
        do {
            let (errors, exit) = try await channel.killingOnCancel {
                let watchdog = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        if await watch.silent(for: silence) {
                            try? await channel.signal(.kill)
                            return
                        }
                    }
                }
                defer { watchdog.cancel() }
                async let feeding: Void = channel.sendInput(Self.chunks(of: input))
                async let complaints = Self.collect(.standardError, of: channel)
                try await channel.receiveOutput(.standardOutput) { data in
                    await watch.heard()
                    try await collector.read(data)
                }
                try await feeding
                return (try await complaints, try await channel.waitForExit())
            }
            await channel.releaseWhenAnswered()
            try Task.checkCancellation()
            if await watch.silent(for: silence) {
                throw ServiceError.guestRequestFailed(
                    "The guest's list of changes sent nothing for \(silence.spoken).")
            }
            guard exit.exitCode == 0 else {
                throw ServiceError.guestRequestFailed(
                    "The guest could not list the workspace's changes: "
                        + GuestText.printable(String(decoding: errors, as: UTF8.self)))
            }
            return try await collector.finish()
        } catch {
            await collector.cancel()
            await channel.releaseWhenAnswered()
            throw error
        }
    }

    // A line of settings, then the manifest, one JSON object a line.
    static func input(manifest: [WorkspaceEntry], excludes: String, ignores: Bool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(AgentSettings(excludes: excludes, ignores: ignores))
        data.append(UInt8(ascii: "\n"))
        for entry in manifest {
            data.append(try encoder.encode(entry))
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }

    private struct AgentSettings: Encodable {
        var excludes: String
        var ignores: Bool
    }

    private static func chunks(of data: Data) -> () async throws -> Data? {
        var offset = 0
        return {
            guard offset < data.count else { return nil }
            let end = min(offset + GuestProcessLimits.maximumChunk, data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
    }

    private static func collect(_ stream: GuestOutputStream, of channel: some GuestProcessChannel) async throws -> Data
    {
        var collected = Data()
        try await channel.receiveOutput(stream) { data in
            collected.append(data.prefix(64 * 1024 - collected.count))
        }
        return collected
    }

    private func patchFile(
        for change: WorkspaceChange, old entry: WorkspaceEntry?, baseline: URL, returned: String,
        format: GitObjectFormat
    ) throws -> GitPatchFile {
        let old: GitPatchSide?
        if change.change == .added {
            old = nil
        } else {
            guard let entry else {
                throw ServiceError.guestRequestFailed(
                    "The guest named \(GuestText.quoted(change.path)) as changed, which the workspace did not have.")
            }
            let content =
                entry.kind == .link
                ? Array((entry.target ?? "").utf8)
                : try host.read(baseline.appending(path: entry.path).path(percentEncoded: false), limit: entry.size)
            old = GitPatchSide(
                mode: entry.kind == .link ? .link : entry.executable ? .executable : .regular, content: content,
                name: git.blobName(of: content, format: format))
        }
        let new: GitPatchSide?
        switch (change.change, change.kind) {
        case (.deleted, _):
            new = nil
        case (_, .link):
            let content = Array((change.target ?? "").utf8)
            new = GitPatchSide(mode: .link, content: content, name: git.blobName(of: content, format: format))
        case (_, .file):
            let content = try host.read(returned + "/" + change.sha256, limit: change.size)
            new = GitPatchSide(
                mode: change.executable ? .executable : .regular, content: content,
                name: git.blobName(of: content, format: format))
        }
        return GitPatchFile(path: change.path, old: old, new: new)
    }

    // A folder's path without the slash a directory's URL ends with, as the host's names are compared.
    static func path(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: - Forget

    // The record and the baseline go; the guest keeps its copy.
    public func forget(_ machine: MachineConfiguration) async throws {
        try? host.remove(Self.path(library.bundle(of: machine).workspaceFolder))
        try await library.recordWorkspace(nil, of: machine)
    }
}

// The agent's stream as it arrives: changed files go to `returned` by their SHA-256.
private actor ChangeCollector {
    private let host: any HostFileSystem
    private let returned: String
    private var stream = WorkspaceStream()
    private var listed = (changes: [WorkspaceChange](), leftOut: [WorkspaceLeftOut](), scanned: 0)
    private var body: (change: WorkspaceChange, sink: any HostByteSink, path: String)?

    init(host: any HostFileSystem, returned: String) {
        self.host = host
        self.returned = returned
    }

    func read(_ data: Data) async throws {
        let records: [WorkspaceStream.Record]
        do {
            records = try stream.read(data)
        } catch {
            throw ServiceError.guestRequestFailed(String(describing: error))
        }
        for record in records {
            switch record {
            case .change(let change) where change.hasBody:
                let path = returned + "/.incoming-" + UUID().uuidString
                body = (change, try host.createFile(path), path)
            case .change(let change):
                listed.changes.append(change)
            case .body(let piece):
                try await body?.sink.write(piece)
            case .bodyEnd:
                guard let (change, sink, path) = body else { continue }
                body = nil
                let digest = try await sink.finish()
                guard digest == change.sha256 else {
                    try? host.remove(path)
                    throw ServiceError.guestRequestFailed(
                        "The guest sent \(GuestText.quoted(change.path)) with a SHA-256 other than it named.")
                }
                let stored = returned + "/" + digest
                if host.status(of: stored) == nil {
                    try host.move(path, to: stored)
                } else {
                    try host.remove(path)
                }
                listed.changes.append(change)
            case .leftOut(let item):
                listed.leftOut.append(item)
            case .end(let scanned):
                listed.scanned = scanned
            }
        }
    }

    func finish() throws -> WorkspaceSync.ListedChanges {
        do {
            try stream.finish()
        } catch {
            throw ServiceError.guestRequestFailed(String(describing: error))
        }
        let changes = listed.changes.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        return WorkspaceSync.ListedChanges(changes: changes, leftOut: listed.leftOut, scanned: listed.scanned)
    }

    func cancel() async {
        await body?.sink.cancel()
        body = nil
    }
}

private actor SilenceWatch {
    private var last = ContinuousClock.now

    func heard() {
        last = .now
    }

    func silent(for limit: Duration) -> Bool {
        ContinuousClock.now - last > limit
    }
}
