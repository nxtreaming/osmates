import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// The host patterns of the person's ~/.ssh/config and the files it includes, as ssh finds them (ADR-0056).
public struct SSHUserConfiguration: PersonSSHConfiguration {
    // OpenSSH's READCONF_MAX_DEPTH.
    public static let maximumDepth = 16

    private let home: URL
    private let excluded: String

    public init(home: URL, excluding ownFile: URL) {
        self.home = home
        excluded = Self.canonical(ownFile)
    }

    public func hostPatterns() async -> [String] {
        var patterns: [String] = []
        read(home.appending(path: ".ssh/config"), depth: 0, into: &patterns)
        return patterns
    }

    private func read(_ file: URL, depth: Int, into patterns: inout [String]) {
        guard depth <= Self.maximumDepth, Self.canonical(file) != excluded,
            let data = try? Data(contentsOf: file), let text = String(validating: data, as: UTF8.self)
        else { return }
        let scan = SSHHostNames.scan(text)
        patterns += scan.patterns
        for include in scan.includes {
            guard let pattern = Self.path(of: include, home: home) else { continue }
            for path in Self.glob(pattern) {
                read(URL(filePath: path), depth: depth + 1, into: &patterns)
            }
        }
    }

    // Nil for a path with a token or an environment variable.
    static func path(of include: String, home: URL) -> String? {
        guard !include.contains("%"), !include.contains("${") else { return nil }
        if include == "~" { return home.path }
        if include.hasPrefix("~/") { return home.path + include.dropFirst() }
        if include.hasPrefix("/") { return include }
        return home.appending(path: ".ssh").path + "/" + include
    }

    private static func glob(_ pattern: String) -> [String] {
        var found = glob_t()
        defer { globfree(&found) }
        guard Darwin.glob(pattern, 0, nil, &found) == 0 else { return [] }
        return (0..<Int(found.gl_pathc)).compactMap { found.gl_pathv[$0].map { String(cString: $0) } }
    }

    // A file's path with its links resolved, and its folder's for one that does not exist.
    static func canonical(_ file: URL) -> String {
        if FileManager.default.fileExists(atPath: file.path) {
            return file.resolvingSymlinksInPath().standardizedFileURL.path
        }
        let folder = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return folder.appending(path: file.lastPathComponent).path
    }
}
