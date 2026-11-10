import Foundation
import OSMatesDomain

// Walks a writable share for its return paths within its limits (ADR-0168): each folder's names in the order of their
// bytes, depth first, so that a scan cut short saw exactly the paths before where it stopped. In a .git it goes only
// where hooks and configurations are, and it follows no link.
public struct ShareScanner: Sendable {
    private let files: any ShareFiles
    private let limits: ShareScanLimits

    public init(files: any ShareFiles, limits: ShareScanLimits = .standard) {
        self.files = files
        self.limits = limits
    }

    // Throws when the share's own folder cannot be listed. `hooksFolders` are hooks folders an earlier scan found.
    public func scan(_ root: String, hooksFolders: [String] = []) throws -> ShareScan {
        var walk = Walk(root: root, limits: limits, hooksFolders: hooksFolders)
        var scan = try walkShare(root, &walk)
        // A hooks folder found outside its repository's folder may sort before it. Twice at most, as a guest that
        // keeps setting new ones could keep the walks going.
        for _ in 0..<2 where walk.foundOutside {
            walk = Walk(root: root, limits: limits, hooksFolders: walk.hooksFolders)
            scan = try walkShare(root, &walk)
        }
        return scan
    }

    private func walkShare(_ root: String, _ walk: inout Walk) throws -> ShareScan {
        let top = try files.entries(of: [], in: root, limit: limits.entries)
        guard !top.isCut else {
            walk.stop(at: "", because: Self.tooManyEntries(limits))
            walk.scan.hooksFolders = walk.hooksFolders
            return walk.scan
        }
        walk.entries = top.entries.count
        visit([], top, underNamedFolder: false, &walk)
        walk.scan.hooksFolders = walk.hooksFolders
        return walk.scan
    }

    // A .git in the folder or in one of its first subfolders; nil when the folder cannot be listed.
    public func holdsRepository(_ root: String) -> Bool? {
        guard let top = try? files.entries(of: [], in: root, limit: limits.entries) else { return nil }
        if top.entries.contains(where: Self.isGitFolder) { return true }
        let folders = top.entries.filter { $0.kind == .folder }.map(\.name).sorted(by: Self.byBytes)
        for name in folders.prefix(limits.repositoryFolders) {
            let inner = try? files.entries(of: [name], in: root, limit: limits.entries)
            if inner?.entries.contains(where: Self.isGitFolder) == true { return true }
        }
        return false
    }

    private struct Walk {
        let root: String
        let limits: ShareScanLimits
        var scan = ShareScan()
        var entries = 0
        var hashed: UInt64 = 0
        // Each repository's core.hooksPath inside the share, relative to it.
        var hooksFolders: [String]
        var foundOutside = false
        var last = ""
        var stopped = false

        init(root: String, limits: ShareScanLimits, hooksFolders: [String]) {
            self.root = root
            self.limits = limits
            self.hooksFolders = hooksFolders
        }

        mutating func stop(at path: String, because reason: String) {
            stopped = true
            scan.stoppedAt = path
            scan.leftOut = reason
        }
    }

    private func visit(_ folder: [String], _ listing: ShareListing, underNamedFolder: Bool, _ walk: inout Walk) {
        let entries = listing.entries.sorted { Self.byBytes($0.name, $1.name) }
        if entries.contains(where: Self.isGitFolder) {
            noteRepository(folder, &walk)
        }
        for entry in entries {
            guard !walk.stopped else { return }
            let path = folder + [entry.name]
            let text = path.joined(separator: "/")
            switch entry.kind {
            case .file:
                note(entry, at: text, path, underNamedFolder: underNamedFolder, &walk)
            case .link:
                note(link: entry, at: text, underNamedFolder: underNamedFolder, &walk)
            case .folder:
                walk.last = text
                guard descends(into: path, walk) else { continue }
                enter(
                    path, text,
                    underNamedFolder: underNamedFolder || ReturnPathRules.shareSieve.names(folder: entry.name), &walk)
            case .other:
                walk.last = text
            }
        }
    }

    private func enter(_ path: [String], _ text: String, underNamedFolder: Bool, _ walk: inout Walk) {
        guard path.count <= limits.depth else {
            unread(text, &walk)
            return
        }
        let room = limits.entries - walk.entries
        guard room > 0 else {
            walk.stop(at: text, because: Self.tooManyEntries(limits))
            return
        }
        let listing: ShareListing
        do {
            listing = try files.entries(of: path, in: walk.root, limit: room)
        } catch {
            unread(text, &walk)
            return
        }
        // The names past the limit are in no order, so nothing in this folder counts as seen.
        guard !listing.isCut else {
            walk.stop(at: text, because: Self.tooManyEntries(limits))
            return
        }
        walk.entries += listing.entries.count
        visit(path, listing, underNamedFolder: underNamedFolder, &walk)
    }

    private func unread(_ path: String, _ walk: inout Walk) {
        guard walk.scan.unread.count < limits.unreadFolders else {
            walk.stop(at: path, because: "more than \(limits.unreadFolders) of its folders could not be read")
            return
        }
        walk.scan.unread.append(path)
    }

    // In a .git: its hooks, its submodules' git folders but their objects, and a core.hooksPath that leads there.
    private func descends(into path: [String], _ walk: Walk) -> Bool {
        let lowered = path.map { $0.lowercased() }
        guard let git = lowered.firstIndex(of: ".git"), git < lowered.count - 1 else { return true }
        let inside = Array(lowered[(git + 1)...])
        if inside[0] == "hooks" { return true }
        if inside[0] == "modules", !inside.contains("objects") { return true }
        let text = lowered.joined(separator: "/")
        return walk.hooksFolders.contains { $0.lowercased().hasPrefix(text + "/") || $0.lowercased() == text }
            || walk.hooksFolders.contains { text.hasPrefix($0.lowercased() + "/") }
    }

    // A repository's core.hooksPath that stays in the share: relative to the folder it runs in, or absolute below the
    // share's folder. Anywhere else, the change of .git/config that set it is what tells.
    private func noteRepository(_ folder: [String], _ walk: inout Walk) {
        walk.scan.repositories.append(folder.joined(separator: "/"))
        let config = folder + [".git", "config"]
        guard let bytes = try? files.read(config, in: walk.root, limit: limits.configBytes),
            let hooksPath = GitConfigFile.hooksPath(in: bytes), !hooksPath.isEmpty
        else { return }
        let base: [String]
        let rest: Substring
        let root = walk.root.hasSuffix("/") ? walk.root : walk.root + "/"
        if hooksPath.hasPrefix(root) {
            base = []
            rest = hooksPath.dropFirst(root.count)
        } else if hooksPath.hasPrefix("/") || hooksPath.hasPrefix("~") {
            return
        } else {
            base = folder
            rest = hooksPath[...]
        }
        var parts = base
        for name in rest.split(separator: "/") where name != "." {
            if name == ".." {
                guard !parts.isEmpty else { return }
                parts.removeLast()
            } else {
                parts.append(String(name))
            }
        }
        let found = parts.joined(separator: "/")
        guard !parts.isEmpty, !walk.hooksFolders.contains(found) else { return }
        walk.hooksFolders.append(found)
        // The walk is yet to reach what is below the repository's folder; elsewhere it may have passed.
        let inside = folder.map { $0.lowercased() }
        if !parts.map({ $0.lowercased() }).starts(with: inside) {
            walk.foundOutside = true
        }
    }

    private func note(
        _ entry: ShareEntry, at text: String, _ path: [String], underNamedFolder: Bool, _ walk: inout Walk
    ) {
        let inHooks = walk.hooksFolders.contains { text.lowercased().hasPrefix($0.lowercased() + "/") }
        guard inHooks || ReturnPathRules.shareSieve.passes(file: entry.name, underNamedFolder: underNamedFolder) else {
            walk.last = text
            return
        }
        let groups = ReturnPathRules.shareGroups(of: text, hooksPaths: walk.hooksFolders)
        guard !groups.isEmpty else {
            walk.last = text
            return
        }
        guard walk.scan.items.count < limits.returnPaths else {
            walk.stop(at: walk.last, because: "it holds more than \(limits.returnPaths) files this Mac can run")
            return
        }
        walk.last = text
        walk.scan.items[text] = ShareScan.Item(mark: mark(of: entry, path, &walk), groups: groups)
    }

    private func mark(of entry: ShareEntry, _ path: [String], _ walk: inout Walk) -> ShareFileMark {
        let unhashed = ShareFileMark.unhashed(
            size: entry.size, modifiedSeconds: entry.modifiedSeconds, modifiedNanoseconds: entry.modifiedNanoseconds,
            executable: entry.executable)
        guard entry.size <= limits.hashedFile, walk.hashed + entry.size <= limits.hashedBytes else { return unhashed }
        // A file that grew past the limit or went since the listing keeps what the listing said of it.
        guard let digest = try? files.sha256(of: path, in: walk.root, limit: limits.hashedFile) else { return unhashed }
        walk.hashed += entry.size
        return .file(sha256: digest, executable: entry.executable)
    }

    private func note(link entry: ShareEntry, at text: String, underNamedFolder: Bool, _ walk: inout Walk) {
        let inHooks = walk.hooksFolders.contains { text.lowercased().hasPrefix($0.lowercased() + "/") }
        guard inHooks || ReturnPathRules.shareSieve.passes(link: entry.name, underNamedFolder: underNamedFolder) else {
            walk.last = text
            return
        }
        let groups = ReturnPathGroup.allCases.filter(
            Set(
                ReturnPathRules.shareGroups(of: text, hooksPaths: walk.hooksFolders)
                    + ReturnPathRules.shareGroups(below: text, hooksPaths: walk.hooksFolders)
            ).contains)
        guard !groups.isEmpty else {
            walk.last = text
            return
        }
        guard walk.scan.items.count < limits.returnPaths else {
            walk.stop(at: walk.last, because: "it holds more than \(limits.returnPaths) files this Mac can run")
            return
        }
        walk.last = text
        walk.scan.items[text] = ShareScan.Item(mark: .link(target: entry.target ?? ""), groups: groups)
    }

    private static func isGitFolder(_ entry: ShareEntry) -> Bool {
        entry.name.lowercased() == ".git" && (entry.kind == .folder || entry.kind == .file)
    }

    static func byBytes(_ first: String, _ second: String) -> Bool {
        first.utf8.lexicographicallyPrecedes(second.utf8)
    }

    private static func tooManyEntries(_ limits: ShareScanLimits) -> String {
        "it holds more than \(limits.entries) files and folders"
    }
}
