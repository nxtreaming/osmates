import Foundation

// What is at a path where an `osmates` command may be, read without following a link (ADR-0127 point 3).
public enum CommandLineEntry: Hashable, Sendable {
    case nothing
    // The target as the link names it, made absolute against the link's folder.
    case link(to: String)
    // A file, a folder or anything else that is not a symbolic link.
    case other
}

// A link named `osmates` in one of the folders OSMates reads.
public struct CommandLineLink: Hashable, Sendable {
    public static let commandName = "osmates"
    static let helper = "Contents/Helpers/osmates"

    public var path: String
    public var target: String

    public init(path: String, target: String) {
        self.path = path
        self.target = target
    }

    public static func command(ofApp app: URL) -> URL {
        app.appending(path: helper)
    }

    // `<name>.app/Contents/Helpers/osmates`, with a name before `.app`.
    public static func isOSMatesCommand(_ target: String) -> Bool {
        app(ofCommand: target) != nil
    }

    public static func app(ofCommand target: String) -> String? {
        let path = target.hasSuffix("/") ? String(target.dropLast()) : target
        guard path.hasSuffix(".app/" + helper) else { return nil }
        let app = String(path.dropLast(helper.count + 1))
        let name = (app as NSString).lastPathComponent
        guard name.count > ".app".count, app.hasPrefix("/") else { return nil }
        return app
    }

    public var app: String? {
        Self.app(ofCommand: target)
    }
}

public struct CommandLineScan: Hashable, Sendable {
    public var personal: CommandLineEntry
    // The build of the app the personal link names, nil when that app is gone or the link is not OSMates'.
    public var personalBuild: AppBuild?
    // A link at $(brew --prefix)/bin/osmates, and whether Homebrew's Caskroom has osmates.
    public var homebrew: CommandLineLink?
    public var hasCaskroom: Bool
    public var byHand: CommandLineLink?
    // The other commands in ~/.local/bin, which the PATH lines serve too.
    public var otherCommands: [String]

    public init(
        personal: CommandLineEntry, personalBuild: AppBuild? = nil, homebrew: CommandLineLink? = nil,
        hasCaskroom: Bool = false, byHand: CommandLineLink? = nil, otherCommands: [String] = []
    ) {
        self.personal = personal
        self.personalBuild = personalBuild
        self.homebrew = homebrew
        self.hasCaskroom = hasCaskroom
        self.byHand = byHand
        self.otherCommands = otherCommands
    }
}

// Where `osmates` is on this account, and whether this copy may link it (ADR-0127 points 3 and 4).
public struct CommandLineState: Hashable, Sendable {
    public enum Personal: Hashable, Sendable {
        case none
        case thisApp
        // version is nil when the app is gone.
        case anotherCopy(app: String, version: String?)
        // A file or a link to another program, which OSMates leaves alone.
        case notOurs
    }

    public enum PathLines: Hashable, Sendable {
        case on
        case off
        // A login shell OSMates does not edit.
        case unsupported(shell: String)
    }

    public enum Blocked: Hashable, Sendable {
        // A disk image, a read-only volume or a translocated copy, as Register (ADR-0083 point 9).
        case readOnly
        // osmatesd of another build runs from another copy.
        case serviceElsewhere(ServiceIdentity)
    }

    public var personal: Personal
    public var homebrew: CommandLineLink?
    public var byHand: CommandLineLink?
    public var pathLines: PathLines
    public var otherCommands: [String]
    public var blocked: Blocked?

    public init(
        personal: Personal, homebrew: CommandLineLink? = nil, byHand: CommandLineLink? = nil,
        pathLines: PathLines = .off, otherCommands: [String] = [], blocked: Blocked? = nil
    ) {
        self.personal = personal
        self.homebrew = homebrew
        self.byHand = byHand
        self.pathLines = pathLines
        self.otherCommands = otherCommands
        self.blocked = blocked
    }

    // `thisApp` is this copy's path with links resolved, as the link names it.
    public static func of(
        _ scan: CommandLineScan, thisApp: String, pathLines: PathLines, readOnly: Bool,
        serviceElsewhere: ServiceIdentity?
    ) -> CommandLineState {
        CommandLineState(
            personal: personal(scan, thisApp: thisApp),
            homebrew: scan.hasCaskroom ? scan.homebrew.flatMap(ours) : nil,
            byHand: scan.byHand.flatMap(ours),
            pathLines: pathLines,
            otherCommands: scan.otherCommands,
            blocked: readOnly ? .readOnly : serviceElsewhere.map(Blocked.serviceElsewhere))
    }

    private static func personal(_ scan: CommandLineScan, thisApp: String) -> Personal {
        switch scan.personal {
        case .nothing:
            return .none
        case .other:
            return .notOurs
        case .link(let target):
            guard let app = CommandLineLink.app(ofCommand: target) else { return .notOurs }
            if standardized(app) == standardized(thisApp) { return .thisApp }
            return .anotherCopy(app: app, version: scan.personalBuild?.version)
        }
    }

    private static func ours(_ link: CommandLineLink) -> CommandLineLink? {
        link.app == nil ? nil : link
    }

    private static func standardized(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
