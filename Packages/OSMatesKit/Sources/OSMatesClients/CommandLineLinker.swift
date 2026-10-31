import Foundation
import OSMatesDomain

// ~/.local/bin/osmates and the links Homebrew and the guide make elsewhere, never followed (ADR-0127 points 1, 3, 5).
public struct CommandLineLinker: Sendable {
    public let home: URL
    public let folder: URL
    let homebrewFolder: URL?
    let caskroom: URL?
    let systemFolder: URL?
    let buildOfApp: @Sendable (URL) -> AppBuild?

    public init(
        home: URL, homebrewFolder: URL?, caskroom: URL?, systemFolder: URL?,
        buildOfApp: @escaping @Sendable (URL) -> AppBuild?
    ) {
        self.home = home
        folder = home.appending(path: ".local/bin", directoryHint: .isDirectory)
        self.homebrewFolder = homebrewFolder
        self.caskroom = caskroom
        self.systemFolder = systemFolder
        self.buildOfApp = buildOfApp
    }

    public static func person(home: URL, buildOfApp: @escaping @Sendable (URL) -> AppBuild?) -> CommandLineLinker {
        CommandLineLinker(
            home: home, homebrewFolder: URL(filePath: "/opt/homebrew/bin", directoryHint: .isDirectory),
            caskroom: URL(filePath: "/opt/homebrew/Caskroom/osmates", directoryHint: .isDirectory),
            systemFolder: URL(filePath: "/usr/local/bin", directoryHint: .isDirectory), buildOfApp: buildOfApp)
    }

    public var personalLink: URL {
        folder.appending(path: CommandLineLink.commandName)
    }

    public static func command(of app: URL) -> URL {
        CommandLineLink.command(ofApp: app.resolvingSymlinksInPath())
    }

    public func scan() -> CommandLineScan {
        let personal = Self.entry(at: personalLink)
        var build: AppBuild?
        if case .link(let target) = personal, let app = CommandLineLink.app(ofCommand: target) {
            build = buildOfApp(URL(filePath: app, directoryHint: .isDirectory))
        }
        return CommandLineScan(
            personal: personal, personalBuild: build,
            homebrew: homebrewFolder.flatMap(Self.link(in:)),
            hasCaskroom: caskroom.map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
                ?? false,
            byHand: systemFolder.flatMap(Self.link(in:)),
            otherCommands: otherCommands())
    }

    // Made beside its place and renamed over it, so a link being replaced is never missing.
    public func link(to app: URL) throws {
        try ownsTheLink()
        let manager = FileManager.default
        for directory in [home.appending(path: ".local", directoryHint: .isDirectory), folder]
        where !manager.fileExists(atPath: directory.path(percentEncoded: false)) {
            do {
                try manager.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            } catch {
                throw ClientError.writeFailed(directory, error.localizedDescription)
            }
        }
        let target = Self.command(of: app).path(percentEncoded: false)
        let temporary = folder.appending(path: ".osmates-\(UUID().uuidString)")
        guard symlink(target, temporary.path(percentEncoded: false)) == 0 else {
            throw ClientError.writeFailed(personalLink, String(cString: strerror(errno)))
        }
        guard rename(temporary.path(percentEncoded: false), personalLink.path(percentEncoded: false)) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.unlink(temporary.path(percentEncoded: false))
            throw ClientError.writeFailed(personalLink, reason)
        }
    }

    public func unlink() throws {
        guard Self.entry(at: personalLink) != .nothing else { return }
        try ownsTheLink()
        guard Darwin.unlink(personalLink.path(percentEncoded: false)) == 0 || errno == ENOENT else {
            throw ClientError.writeFailed(personalLink, String(cString: strerror(errno)))
        }
    }

    // Only a link whose app is gone, as BundleProgram follows a moved bundle for osmatesd.
    @discardableResult
    public func repairIfGone(app: URL) throws -> Bool {
        guard case .link(let target) = Self.entry(at: personalLink), CommandLineLink.isOSMatesCommand(target),
            !FileManager.default.fileExists(atPath: target)
        else { return false }
        try link(to: app)
        return true
    }

    public func otherCommands() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { !$0.hasPrefix(".") && $0 != CommandLineLink.commandName }.sorted()
    }

    private func ownsTheLink() throws {
        switch Self.entry(at: personalLink) {
        case .nothing:
            return
        case .link(let target) where CommandLineLink.isOSMatesCommand(target):
            return
        case .link, .other:
            throw ClientError.notOurs(personalLink)
        }
    }

    static func link(in folder: URL) -> CommandLineLink? {
        let path = folder.appending(path: CommandLineLink.commandName)
        guard case .link(let target) = entry(at: path) else { return nil }
        return CommandLineLink(path: path.path(percentEncoded: false), target: target)
    }

    static func entry(at path: URL) -> CommandLineEntry {
        var status = stat()
        guard lstat(path.path(percentEncoded: false), &status) == 0 else { return .nothing }
        guard status.st_mode & S_IFMT == S_IFLNK else { return .other }
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path.path(percentEncoded: false))
        else { return .other }
        return .link(to: absolute(target, from: path.deletingLastPathComponent().path(percentEncoded: false)))
    }

    // `.` and `..` resolved by hand: standardizedFileURL would also drop a /private prefix.
    static func absolute(_ target: String, from folder: String) -> String {
        var parts: [Substring] = []
        for part in (target.hasPrefix("/") ? target : folder + "/" + target).split(separator: "/") {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
