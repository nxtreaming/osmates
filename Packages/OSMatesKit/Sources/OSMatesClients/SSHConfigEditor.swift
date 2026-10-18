import Foundation
import OSMatesDomain

// A marked `Include` at the top of ~/.ssh/config, so OSMates' options beat the person's `Host *` (ADR-0056).
public struct SSHConfigEditor: Sendable {
    public enum Status: Equatable, Sendable {
        case installed
        // An `Include` of OSMates' file that the person wrote before any `Host` or `Match`: uninstall leaves it.
        case installedByHand
        case notInstalled
        // There is no ~/.ssh/config: install makes it.
        case noFile
        case unreadable(String)
    }

    // OSMates' ssh_config, which osmatesd writes and the Include names.
    public static var defaultIncludedFile: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/SSH/config")
    }

    public let file: URL
    public let includedFile: URL
    private let home: URL

    static let marker = "# OSMates: osmates ssh-config uninstall removes these two lines."
    // Uninstall deletes a file only when it holds nothing else and install made it, which this marker says.
    static let creatingMarker = "# OSMates made this file; osmates ssh-config uninstall removes these two lines and it."

    public init(home: URL, includedFile: URL) {
        self.home = home
        file = home.appending(path: ".ssh/config")
        self.includedFile = includedFile
    }

    public var backup: URL {
        URL(filePath: file.path + ".osmates-backup")
    }

    // ssh_config(5): Include takes `~`, tokens and environment variables; the path is double-quoted for its space.
    public var includeLine: String {
        let homePath = home.standardizedFileURL.path
        let path = includedFile.standardizedFileURL.path
        let shown = path.hasPrefix(homePath + "/") ? "~" + path.dropFirst(homePath.count) : Substring(path)
        let escaped = shown.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"").replacing("%", with: "%%")
        return "Include \"\(escaped)\""
    }

    // What install puts at the top of a file it does not make, and the file it makes when there is none.
    public var addedLines: String {
        "\(Self.marker)\n\(includeLine)"
    }

    public var createdLines: String {
        "\(Self.creatingMarker)\n\(includeLine)"
    }

    public func status() -> Status {
        do {
            guard let text = try text(of: ConfigurationFileWriter.contents(of: file)) else { return .noFile }
            let lines = Self.lines(text)
            if Self.markedRange(in: lines, include: includeLine) != nil { return .installed }
            return personsInclude(in: lines) == nil ? .notInstalled : .installedByHand
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    // Nil when the include is in already, OSMates' or the person's.
    public func planInstall() throws -> ConfigurationChange? {
        guard let original = try read() else {
            return ConfigurationChange(
                file: file, before: nil, after: createdLines, backup: nil, original: nil,
                updated: Data("\(createdLines)\n".utf8))
        }
        let text = try text(of: original) ?? ""
        let lines = Self.lines(text)
        guard Self.markedRange(in: lines, include: includeLine) == nil, personsInclude(in: lines) == nil else {
            return nil
        }
        let end = lines.first.map { $0.hasSuffix("\r") } == true ? "\r\n" : "\n"
        let updated = Self.marker + end + includeLine + end + end + text
        return ConfigurationChange(
            file: file, before: nil, after: addedLines, backup: backup, original: original,
            updated: Data(updated.utf8))
    }

    // Nil when the include is not in. The lines go, with the blank line install put after them at the top; a file
    // install made and nothing else holds goes too. An include the person wrote is theirs to remove.
    public func planUninstall() throws -> ConfigurationChange? {
        guard let original = try read(), let text = try text(of: original) else { return nil }
        var lines = Self.lines(text)
        guard let range = Self.markedRange(in: lines, include: includeLine) else {
            if let line = personsInclude(in: lines) { throw ClientError.addedByThePerson(file, line: line) }
            return nil
        }
        let made = Self.trimmed(lines[range.lowerBound]) == Self.creatingMarker
        let before = lines[range].map(Self.trimmed).joined(separator: "\n")
        lines.removeSubrange(range)
        if range.lowerBound == 0, lines.count > 1, Self.trimmed(lines[0]).isEmpty {
            lines.removeFirst()
        }
        let remaining = lines.joined(separator: "\n")
        let deletes = made && remaining.isEmpty
        return ConfigurationChange(
            file: file, before: before, after: nil, backup: nil, original: original,
            updated: deletes ? nil : Data(remaining.utf8), deletesFile: deletes)
    }

    // A file that cannot be written, as one a configuration manager links from a read-only store, is the person's.
    public func apply(_ change: ConfigurationChange) throws {
        let manager = FileManager.default
        let target = change.file.resolvingSymlinksInPath()
        let folder = target.deletingLastPathComponent()
        let writable =
            manager.fileExists(atPath: target.path)
            ? manager.isWritableFile(atPath: target.path) && manager.isWritableFile(atPath: folder.path)
            : !manager.fileExists(atPath: folder.path) || manager.isWritableFile(atPath: folder.path)
        guard writable else {
            let edit: ClientError.HandEdit = change.after == nil ? .remove(change.before ?? "") : .add(includeLine)
            throw ClientError.readOnly(change.file, edit)
        }
        try ConfigurationFileWriter(fileMode: 0o600, directoryMode: 0o700).apply(change)
    }

    private func read() throws -> Data? {
        do {
            return try ConfigurationFileWriter.contents(of: file.resolvingSymlinksInPath())
        } catch {
            throw ClientError.malformedFile(file, error.localizedDescription)
        }
    }

    private func text(of data: Data?) throws -> String? {
        guard let data else { return nil }
        guard let text = String(validating: data, as: UTF8.self) else {
            throw ClientError.malformedFile(file, "it is not UTF-8 text.")
        }
        return text
    }

    // Lines without their LF, so that joining them with LF gives the text back byte for byte; a CR stays.
    static func lines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map {
            String(Substring($0))
        }
    }

    static func trimmed(_ line: String) -> String {
        line.hasSuffix("\r") ? String(line.dropLast()) : line
    }

    // ssh reads an `Include` before the first `Host` or `Match` for every host.
    private func personsInclude(in lines: [String]) -> String? {
        let target = SSHUserConfiguration.canonical(includedFile)
        for line in lines.map(Self.trimmed) {
            guard let directive = SSHHostNames.directive(Substring(line)) else { continue }
            switch directive.keyword {
            case "host", "match":
                return nil
            case "include":
                let paths = directive.arguments.compactMap { SSHUserConfiguration.path(of: $0, home: home) }
                if paths.contains(where: { SSHUserConfiguration.canonical(URL(filePath: $0)) == target }) {
                    return line.trimmingCharacters(in: .whitespaces)
                }
            default:
                continue
            }
        }
        return nil
    }

    static func markedRange(in lines: [String], include: String) -> Range<Int>? {
        guard lines.count > 1 else { return nil }
        let index = (0..<lines.count - 1).first { index in
            [marker, creatingMarker].contains(trimmed(lines[index])) && trimmed(lines[index + 1]) == include
        }
        return index.map { $0..<$0 + 2 }
    }
}
