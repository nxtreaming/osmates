import Foundation
import OSMatesDomain

// What Settings > General > Command Line needs of the Mac, which the app composes over OSMatesClients (ADR-0127).
public struct CommandLineSetup: Sendable {
    public struct Shell: Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            // Two lines at the end of the person's file, after a copy to `backup`.
            case appends(file: String, backup: String)
            // A file the switch makes, and removes when nothing else is left in it.
            case makes(file: String)
            // fish's file of OSMates' own in conf.d.
            case ownFile(file: String)
            case unsupported(shell: String)
        }

        public var kind: Kind
        // Why the file could not be read; the switch then stays as it is.
        public var unreadable: String?

        public init(kind: Kind, unreadable: String? = nil) {
            self.kind = kind
            self.unreadable = unreadable
        }
    }

    // addPath's failure for a file that can't be written: the person adds `lines` to it.
    public struct ReadOnlyFile: Error, Hashable, Sendable {
        public var file: String
        public var lines: String

        public init(file: String, lines: String) {
            self.file = file
            self.lines = lines
        }
    }

    public var personalLink: String
    public var folder: String
    public var display: @Sendable (String) -> String
    public var state: @Sendable (_ serviceElsewhere: ServiceIdentity?) -> CommandLineState
    public var shell: @Sendable () -> Shell
    public var link: @Sendable () throws -> Void
    public var unlink: @Sendable () throws -> Void
    public var addPath: @Sendable () throws -> Void
    public var removePath: @Sendable () throws -> Void
    // Nil where the launch repairs nothing: a read-only copy, or a Debug build outside a UI test's home.
    public var repair: (@Sendable () throws -> Void)?

    public init(
        personalLink: String, folder: String, display: @escaping @Sendable (String) -> String,
        state: @escaping @Sendable (_ serviceElsewhere: ServiceIdentity?) -> CommandLineState,
        shell: @escaping @Sendable () -> Shell, link: @escaping @Sendable () throws -> Void,
        unlink: @escaping @Sendable () throws -> Void, addPath: @escaping @Sendable () throws -> Void,
        removePath: @escaping @Sendable () throws -> Void, repair: (@Sendable () throws -> Void)?
    ) {
        self.personalLink = personalLink
        self.folder = folder
        self.display = display
        self.state = state
        self.shell = shell
        self.link = link
        self.unlink = unlink
        self.addPath = addPath
        self.removePath = removePath
        self.repair = repair
    }
}
