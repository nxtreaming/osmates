import Foundation
import OSMatesDomain

// The Mac's git, which reads the person's repository for a workspace's push and runs nothing it configures, and the
// objects git names files by (ADR-0082 point 6).
public protocol HostGit: Sendable {
    // Nil outside a work tree; `ServiceError.gitUnavailable` without Xcode or the Command Line Tools.
    func workTree(at folder: String) async throws -> GitWorkTree?
    // Untracked files no rule ignores and submodules' tracked files too, below the top.
    func listFiles(_ tree: GitWorkTree) async throws -> [String]
    // Without what it includes.
    func localConfig(gitDir: String) async throws -> [GitConfigTemplate.Entry]
    // The excludes file git reads for the tree at `top`, from any scope of its configuration; empty without one.
    func excludes(of top: String) async throws -> String
    func blobName(of content: [UInt8], format: GitObjectFormat) -> String
}

public struct GitWorkTree: Hashable, Sendable {
    public var top: String
    public var gitDir: String
    // The git folder a linked work tree shares with its main one; the git folder itself otherwise.
    public var commonDir: String
    public var submodules: [GitSubmodule]
    public var commit: String?
    public var objectFormat: GitObjectFormat
    // core.hooksPath as the configuration gives it.
    public var hooksPath: String?
    public var hasAlternates: Bool

    public init(
        top: String, gitDir: String, commonDir: String, submodules: [GitSubmodule] = [], commit: String? = nil,
        objectFormat: GitObjectFormat = .sha1, hooksPath: String? = nil, hasAlternates: Bool = false
    ) {
        self.top = top
        self.gitDir = gitDir
        self.commonDir = commonDir
        self.submodules = submodules
        self.commit = commit
        self.objectFormat = objectFormat
        self.hooksPath = hooksPath
        self.hasAlternates = hasAlternates
    }

    public var isLinked: Bool { gitDir != commonDir }
}

public struct GitSubmodule: Hashable, Sendable {
    // Below the superproject's top.
    public var path: String
    public var gitDir: String

    public init(path: String, gitDir: String) {
        self.path = path
        self.gitDir = gitDir
    }
}
