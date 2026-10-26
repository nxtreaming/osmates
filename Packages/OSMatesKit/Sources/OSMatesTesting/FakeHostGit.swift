import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Work trees by their top, with the files and configurations a test gives them (ADR-0082).
public final class FakeHostGit: HostGit {
    private struct State {
        var trees: [String: GitWorkTree] = [:]
        var files: [String: [String]] = [:]
        var configs: [String: [GitConfigTemplate.Entry]] = [:]
        var excludes = ""
        var isAvailable = true
        var calls: [String] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func addTree(_ tree: GitWorkTree, files: [String]) {
        state.withLock { state in
            state.trees[tree.top] = tree
            state.files[tree.top] = files
        }
    }

    public func setConfig(_ entries: [GitConfigTemplate.Entry], of gitDir: String) {
        state.withLock { $0.configs[gitDir] = entries }
    }

    public var excludes: String {
        get { state.withLock { $0.excludes } }
        set { state.withLock { $0.excludes = newValue } }
    }

    // False answers as a Mac without Xcode or the Command Line Tools.
    public var isAvailable: Bool {
        get { state.withLock { $0.isAvailable } }
        set { state.withLock { $0.isAvailable = newValue } }
    }

    // "workTree <folder>", "listFiles <top>", "localConfig <gitDir>" and "excludes <top>", in order.
    public var calls: [String] {
        state.withLock { $0.calls }
    }

    public func workTree(at folder: String) throws -> GitWorkTree? {
        try state.withLock { state in
            state.calls.append("workTree \(folder)")
            guard state.isAvailable else { throw ServiceError.gitUnavailable }
            return state.trees.values.first { folder == $0.top || folder.hasPrefix($0.top + "/") }
        }
    }

    public func listFiles(_ tree: GitWorkTree) throws -> [String] {
        state.withLock { state in
            state.calls.append("listFiles \(tree.top)")
            return state.files[tree.top] ?? []
        }
    }

    public func localConfig(gitDir: String) throws -> [GitConfigTemplate.Entry] {
        state.withLock { state in
            state.calls.append("localConfig \(gitDir)")
            return state.configs[gitDir] ?? []
        }
    }

    public func excludes(of top: String) throws -> String {
        state.withLock { state in
            state.calls.append("excludes \(top)")
            return state.excludes
        }
    }

    public func blobName(of content: [UInt8], format: GitObjectFormat) -> String {
        Self.blobName(of: content, format: format)
    }

    public static func blobName(of content: [UInt8], format: GitObjectFormat) -> String {
        let bytes = Array("blob \(content.count)\0".utf8) + content
        switch format {
        case .sha1: return Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        case .sha256: return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }
}
