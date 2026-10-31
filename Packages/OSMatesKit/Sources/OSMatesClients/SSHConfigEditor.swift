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
        let shown = DisplayPath.abbreviated(includedFile, home: home)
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
            guard let data = try ConfigurationFileWriter.contents(of: file) else { return .noFile }
            let lines = try ConfigurationFileWriter.lines(ConfigurationFileWriter.text(of: data, file: file))
            if markedRange(in: lines) != nil { return .installed }
            return personsInclude(in: lines) == nil ? .notInstalled : .installedByHand
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    // Nil when the include is in already, OSMates' or the person's.
    public func planInstall() throws -> ConfigurationChange? {
        guard let original = try ConfigurationFileWriter.read(file) else {
            return ConfigurationChange(
                file: file, before: nil, after: createdLines, backup: nil, original: nil,
                updated: Data("\(createdLines)\n".utf8))
        }
        let text = try ConfigurationFileWriter.text(of: original, file: file)
        let lines = ConfigurationFileWriter.lines(text)
        guard markedRange(in: lines) == nil, personsInclude(in: lines) == nil else {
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
        guard let original = try ConfigurationFileWriter.read(file) else { return nil }
        var lines = try ConfigurationFileWriter.lines(ConfigurationFileWriter.text(of: original, file: file))
        guard let range = markedRange(in: lines) else {
            if let line = personsInclude(in: lines) { throw ClientError.addedByThePerson(file, line: line) }
            return nil
        }
        let made = ConfigurationFileWriter.trimmed(lines[range.lowerBound]) == Self.creatingMarker
        let before = lines[range].map(ConfigurationFileWriter.trimmed).joined(separator: "\n")
        lines.removeSubrange(range)
        if range.lowerBound == 0, lines.count > 1, ConfigurationFileWriter.trimmed(lines[0]).isEmpty {
            lines.removeFirst()
        }
        let remaining = lines.joined(separator: "\n")
        let deletes = made && remaining.isEmpty
        return ConfigurationChange(
            file: file, before: before, after: nil, backup: nil, original: original,
            updated: deletes ? nil : Data(remaining.utf8), deletesFile: deletes)
    }

    public func apply(_ change: ConfigurationChange) throws {
        try ConfigurationFileWriter.checkWritable(
            change, handEdit: change.after == nil ? .remove(change.before ?? "") : .add(includeLine))
        try ConfigurationFileWriter(fileMode: 0o600, directoryMode: 0o700).apply(change)
    }

    // ssh reads an `Include` before the first `Host` or `Match` for every host.
    private func personsInclude(in lines: [String]) -> String? {
        let target = SSHUserConfiguration.canonical(includedFile)
        for line in lines.map(ConfigurationFileWriter.trimmed) {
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

    private func markedRange(in lines: [String]) -> Range<Int>? {
        ConfigurationFileWriter.markedRange(in: lines, markers: [Self.marker, Self.creatingMarker], line: includeLine)
    }
}
