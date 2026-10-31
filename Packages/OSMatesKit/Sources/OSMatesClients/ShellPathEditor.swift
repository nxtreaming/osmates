import Foundation
import OSMatesDomain

// ~/.local/bin last on the PATH, from the login shell's startup file (ADR-0127 point 2).
public struct ShellPathEditor: Sendable {
    public enum LoginShell: Hashable, Sendable {
        case zsh, bash, fish
        case other(String)

        public init(path: String) {
            switch (path as NSString).lastPathComponent {
            case "zsh": self = .zsh
            case "bash": self = .bash
            case "fish": self = .fish
            default: self = .other(path)
            }
        }

        // The account's shell in the user database, as Terminal starts it; the person's shell is not run.
        public static var current: LoginShell {
            guard let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell else { return .zsh }
            return LoginShell(path: String(cString: shell))
        }
    }

    public enum Status: Equatable, Sendable {
        case installed(madeFile: Bool)
        case notInstalled
        // The file is missing: install makes it.
        case noFile
        case unsupported(shell: String)
        case unreadable(String)
    }

    static let marker = "# OSMates: Settings > General > Command Line removes these two lines."
    static let creatingMarker =
        "# OSMates made this file; Settings > General > Command Line removes these two lines and it."
    static let fishCreatingMarker = "# OSMates made this file; Settings > General > Command Line removes it."
    // Last, so it shadows no command, and once, so that a nested login shell does not add it again.
    static let pathLine =
        #"case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$PATH:$HOME/.local/bin" ;; esac"#
    static let fishPathLine = "fish_add_path --path --append ~/.local/bin"

    public let home: URL
    public let shell: LoginShell

    public init(home: URL, shell: LoginShell) {
        self.home = home
        self.shell = shell
    }

    // bash reads the first of its three that exists, so the file is chosen when it is read.
    public var file: URL? {
        switch shell {
        case .zsh:
            return home.appending(path: ".zprofile")
        case .bash:
            let files = [".bash_profile", ".bash_login", ".profile"].map { home.appending(path: $0) }
            return files.first { Self.exists($0) } ?? files[0]
        case .fish:
            return home.appending(path: ".config/fish/conf.d/osmates.fish")
        case .other:
            return nil
        }
    }

    public var backup: URL? {
        file.map { URL(filePath: $0.path(percentEncoded: false) + ".osmates-backup") }
    }

    var line: String {
        shell == .fish ? Self.fishPathLine : Self.pathLine
    }

    var makingMarker: String {
        shell == .fish ? Self.fishCreatingMarker : Self.creatingMarker
    }

    // What install adds at the end of a file, and the file it makes when there is none.
    public var addedLines: String {
        "\(Self.marker)\n\(line)"
    }

    public var createdLines: String {
        "\(makingMarker)\n\(line)"
    }

    public func status() -> Status {
        if case .other(let path) = shell { return .unsupported(shell: path) }
        guard let file else { return .noFile }
        do {
            guard let data = try ConfigurationFileWriter.read(file) else { return .noFile }
            let lines = try ConfigurationFileWriter.lines(ConfigurationFileWriter.text(of: data, file: file))
            guard let range = markedRange(in: lines) else { return .notInstalled }
            return .installed(madeFile: ConfigurationFileWriter.trimmed(lines[range.lowerBound]) == makingMarker)
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    // Nil when the lines are in, or the shell is not one OSMates edits.
    public func planInstall() throws -> ConfigurationChange? {
        guard let file else { return nil }
        guard let original = try ConfigurationFileWriter.read(file) else {
            return ConfigurationChange(
                file: file, before: nil, after: createdLines, backup: nil, original: nil,
                updated: Data("\(createdLines)\n".utf8))
        }
        let text = try ConfigurationFileWriter.text(of: original, file: file)
        let lines = ConfigurationFileWriter.lines(text)
        guard markedRange(in: lines) == nil else { return nil }
        let end = lines.first.map { $0.hasSuffix("\r") } == true ? "\r\n" : "\n"
        var updated = text
        // On scalars: a String takes CR LF for one Character, which is no "\n".
        if !text.isEmpty {
            updated += text.unicodeScalars.last == "\n" ? end : end + end
        }
        updated += Self.marker + end + line + end
        return ConfigurationChange(
            file: file, before: nil, after: addedLines, backup: backup, original: original,
            updated: Data(updated.utf8))
    }

    // The lines go with the blank line before them, and a file install made goes once nothing else is in it.
    // A file without a final line end keeps the one install gave it; the backup has the original.
    public func planUninstall() throws -> ConfigurationChange? {
        guard let file, let original = try ConfigurationFileWriter.read(file) else { return nil }
        var lines = try ConfigurationFileWriter.lines(ConfigurationFileWriter.text(of: original, file: file))
        guard let range = markedRange(in: lines) else { return nil }
        let made = ConfigurationFileWriter.trimmed(lines[range.lowerBound]) == makingMarker
        let before = lines[range].map(ConfigurationFileWriter.trimmed).joined(separator: "\n")
        let blankBefore = range.lowerBound > 0 && ConfigurationFileWriter.trimmed(lines[range.lowerBound - 1]).isEmpty
        lines.removeSubrange((blankBefore ? range.lowerBound - 1 : range.lowerBound)..<range.upperBound)
        let remaining = lines.joined(separator: "\n")
        let deletes = made && remaining.isEmpty
        return ConfigurationChange(
            file: file, before: before, after: nil, backup: nil, original: original,
            updated: deletes ? nil : Data(remaining.utf8), deletesFile: deletes)
    }

    public func apply(_ change: ConfigurationChange) throws {
        try ConfigurationFileWriter.checkWritable(
            change, handEdit: change.after == nil ? .remove(change.before ?? "") : .append(change.after ?? addedLines))
        try ConfigurationFileWriter(fileMode: 0o644).apply(change)
    }

    private func markedRange(in lines: [String]) -> Range<Int>? {
        ConfigurationFileWriter.markedRange(in: lines, markers: [Self.marker, makingMarker], line: line)
    }

    private static func exists(_ file: URL) -> Bool {
        FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
    }
}
