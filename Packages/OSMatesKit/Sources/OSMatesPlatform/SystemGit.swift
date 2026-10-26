import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// Never /usr/bin/git, which asks the person to install the tools (ADR-0082 point 6). No call writes, locks, prompts or
// runs a fsmonitor program the repository or a submodule configures.
public struct SystemGit: HostGit {
    private let developerFolder: @Sendable () -> String?

    public init(developerFolder: @escaping @Sendable () -> String? = SystemGit.activeDeveloperFolder) {
        self.developerFolder = developerFolder
    }

    // `xcode-select -p`, which itself never prompts.
    public static func activeDeveloperFolder() -> String? {
        guard let output = try? run(URL(filePath: "/usr/bin/xcode-select"), ["-p"], in: nil), output.status == 0
        else { return nil }
        let folder = String(decoding: output.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return folder.isEmpty ? nil : folder
    }

    private func executable() throws -> URL {
        guard let folder = developerFolder() else { throw ServiceError.gitUnavailable }
        let git = URL(filePath: folder).appending(path: "usr/bin/git")
        guard FileManager.default.isExecutableFile(atPath: git.path(percentEncoded: false)) else {
            throw ServiceError.gitUnavailable
        }
        return git
    }

    static let safety = ["-c", "core.fsmonitor=false", "-c", "core.quotepath=off", "--no-optional-locks"]

    private func git(_ arguments: [String], in folder: String?) throws -> Output {
        try Self.run(try executable(), Self.safety + arguments, in: folder)
    }

    // The output of a call that has to succeed.
    private func succeeding(_ arguments: [String], in folder: String?) throws -> Data {
        let output = try git(arguments, in: folder)
        guard output.status == 0 else {
            throw ServiceError.workspaceRefused(
                "git \(arguments.joined(separator: " ")) failed: "
                    + String(decoding: output.standardError.prefix(2048), as: UTF8.self))
        }
        return output.standardOutput
    }

    public func workTree(at folder: String) throws -> GitWorkTree? {
        let inside = try git(["rev-parse", "--is-inside-work-tree"], in: folder)
        guard inside.status == 0, Self.lines(inside.standardOutput).first == "true" else { return nil }
        let paths = Self.lines(
            try succeeding(
                ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"],
                in: folder))
        guard paths.count == 3 else {
            throw ServiceError.workspaceRefused("git did not name the work tree of \(folder).")
        }
        let format = Self.lines(try succeeding(["rev-parse", "--show-object-format"], in: folder)).first
        let head = try git(["rev-parse", "--verify", "-q", "HEAD"], in: folder)
        let hooks = try git(["config", "--get", "core.hooksPath"], in: paths[0])
        let commonDir = paths[2]
        return GitWorkTree(
            top: paths[0], gitDir: paths[1], commonDir: commonDir,
            submodules: try submodules(of: paths[0], below: ""),
            commit: head.status == 0 ? Self.lines(head.standardOutput).first : nil,
            objectFormat: format == "sha256" ? .sha256 : .sha1,
            hooksPath: hooks.status == 0 ? Self.lines(hooks.standardOutput).first : nil,
            hasAlternates: FileManager.default.fileExists(atPath: commonDir + "/objects/info/alternates"))
    }

    // One that is not checked out has no git folder and is left out.
    private func submodules(of top: String, below prefix: String) throws -> [GitSubmodule] {
        var found: [GitSubmodule] = []
        for entry in try succeeding(["ls-files", "-s", "-z"], in: top).split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard text.hasPrefix("160000 "), let tab = text.firstIndex(of: "\t") else { continue }
            let path = String(text[text.index(after: tab)...])
            let checkout = top + "/" + path
            guard FileManager.default.fileExists(atPath: checkout + "/.git") else { continue }
            let gitDir = Self.lines(
                try succeeding(["rev-parse", "--path-format=absolute", "--git-dir"], in: checkout)
            ).first
            guard let gitDir else { continue }
            found.append(GitSubmodule(path: prefix + path, gitDir: gitDir))
            found += try submodules(of: checkout, below: prefix + path + "/")
        }
        return found
    }

    public func listFiles(_ tree: GitWorkTree) throws -> [String] {
        let top = try succeeding(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], in: tree.top)
        let nested = try succeeding(["ls-files", "-z", "--cached", "--recurse-submodules"], in: tree.top)
        var seen = Set<[UInt8]>()
        var names: [String] = []
        for entry in top.split(separator: 0) + nested.split(separator: 0) where seen.insert(Array(entry)).inserted {
            let name = String(decoding: entry, as: UTF8.self)
            guard !name.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { continue }
            names.append(name)
        }
        return names
    }

    public func localConfig(gitDir: String) throws -> [GitConfigTemplate.Entry] {
        GitConfigTemplate.entries(
            fromList: try succeeding(
                ["config", "--file", gitDir + "/config", "--no-includes", "--list", "-z"], in: nil))
    }

    // Unset, git reads $XDG_CONFIG_HOME/git/ignore or ~/.config/git/ignore (git-config(1)).
    public func excludes(of top: String) throws -> String {
        let configured = try git(["config", "--path", "--get", "core.excludesFile"], in: top)
        let path: String
        if configured.status == 0, let named = Self.lines(configured.standardOutput).first, !named.isEmpty {
            path = named
        } else if let config = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !config.isEmpty {
            path = config + "/git/ignore"
        } else {
            path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/git/ignore")
                .path(percentEncoded: false)
        }
        guard let data = FileManager.default.contents(atPath: path) else { return "" }
        return String(decoding: data.prefix(1 << 20), as: UTF8.self)
    }

    public func blobName(of content: [UInt8], format: GitObjectFormat) -> String {
        let header = Array("blob \(content.count)\0".utf8)
        switch format {
        case .sha1:
            var hash = Insecure.SHA1()
            hash.update(data: header)
            hash.update(data: content)
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        case .sha256:
            var hash = SHA256()
            hash.update(data: header)
            hash.update(data: content)
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Output {
        var status: Int32
        var standardOutput: Data
        var standardError: Data
    }

    // Both streams are read to their end before the wait, so that a full pipe never holds git.
    static func run(_ program: URL, _ arguments: [String], in folder: String?) throws -> Output {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        if let folder {
            process.currentDirectoryURL = URL(filePath: folder)
        }
        var environment = ProcessInfo.processInfo.environment
        for name in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_CONFIG_PARAMETERS"] {
            environment[name] = nil
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["LC_ALL"] = "en_US.UTF-8"
        process.environment = environment
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let collected = Collected()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            collected.errors = (try? errors.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        let standardOutput = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        group.wait()
        process.waitUntilExit()
        return Output(
            status: process.terminationStatus, standardOutput: standardOutput, standardError: collected.errors)
    }

    // Written by one reader thread before the group's wait returns.
    private final class Collected: @unchecked Sendable {
        var errors = Data()
    }

    static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init).filter { !$0.isEmpty }
    }
}
