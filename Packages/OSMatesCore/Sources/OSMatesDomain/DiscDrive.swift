import Foundation

// ADR-0152.
public struct DiscDrive: Codable, Hashable, Sendable {
    public var disc: URL?
    // Nil is the person's drive; a required one holds OSMates' own disc.
    public var isRequired: Bool?

    public init(disc: URL? = nil, isRequired: Bool? = nil) {
        self.disc = disc
        self.isRequired = isRequired
    }

    public var required: Bool {
        isRequired == true
    }

    // The engine's root hub ports 4 to 8 (ADR-0023).
    public static let most = 5
    public static let guestWait = Duration.seconds(10)
    // An insert's whole budget: the open, Virtualization.framework's clone and its attach.
    public static let openLimit = Duration.seconds(15)

    public static func validate(_ drives: [DiscDrive]) throws(DiscDriveError) {
        guard drives.count <= most else { throw .tooMany(drives.count) }
        for disc in drives.compactMap(\.disc) {
            try check(disc)
        }
    }

    public static func check(_ disc: URL) throws(DiscDriveError) {
        guard disc.isFileURL, disc.path(percentEncoded: false).hasPrefix("/") else {
            throw .notAFilePath(disc.isFileURL ? disc.path(percentEncoded: false) : disc.absoluteString)
        }
    }
}

// Drives count from 1.
public enum DiscChange: Codable, Hashable, Sendable {
    case insert(URL, drive: Int, force: Bool)
    case eject(drive: Int, force: Bool)

    enum InsertCodingKeys: String, CodingKey {
        case _0 = "disc"
        case drive, force
    }

    public var drive: Int {
        switch self {
        case .insert(_, let drive, _), .eject(let drive, _): drive
        }
    }

    public var force: Bool {
        switch self {
        case .insert(_, _, let force), .eject(_, let force): force
        }
    }

    public var disc: URL? {
        if case .insert(let disc, _, _) = self { disc } else { nil }
    }

    // Nil for a number the machine has no drive of, however far out.
    public func index(among drives: [DiscDrive]) -> Int? {
        drive >= 1 && drive <= drives.count ? drive - 1 : nil
    }

    public var forced: DiscChange {
        switch self {
        case .insert(let disc, let drive, _): .insert(disc, drive: drive, force: true)
        case .eject(let drive, _): .eject(drive: drive, force: true)
        }
    }
}

extension DiscChange: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case insert, eject
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .insert: .insert
        case .eject: .eject
        }
    }
}

extension DiscChange: CustomStringConvertible {
    // "disc x.iso in drive 1", "eject drive 1, forced"
    public var description: String {
        let change =
            switch self {
            case .insert(let disc, let drive, _): "disc \(DiscFile.name(of: disc)) in drive \(drive)"
            case .eject(let drive, _): "eject drive \(drive)"
            }
        return change + (force ? ", forced" : "")
    }
}

public struct DiscStatus: Codable, Hashable, Sendable {
    public var drive: Int
    public var disc: URL?
    public var isHeldByGuest: Bool

    public init(drive: Int, disc: URL? = nil, isHeldByGuest: Bool = false) {
        self.drive = drive
        self.disc = disc
        self.isHeldByGuest = isHeldByGuest
    }
}

public enum DiscEjection: String, Codable, Hashable, Sendable, CaseIterable {
    case person, guest, forced
}

public enum DiscRefusal: Error, Codable, Hashable, Sendable {
    // A folder on the way counts too when the worker opens it.
    case link
    case notRegular
    case tooSmall
    case notSectorMultiple
    case protected
    // Virtualization.framework reads a clone, which another volume cannot hold.
    case otherVolume
    case missing
    case unreadable(String)
    case askingPermission(folder: String)
    // The person turned the worker's access to the folder off, or never answered macOS's question about it.
    case notAllowed(folder: String)

    public var isTemporary: Bool {
        if case .askingPermission = self { true } else { false }
    }

    // "x.iso is a link: choose the file itself."
    public func sentence(name: String) -> String {
        switch self {
        case .link: "\(name) is a link, or on the way through one: choose the file itself."
        case .notRegular: "\(name) is not a file."
        case .tooSmall: "\(name) holds less than one \(DiscFile.sectorSize)-byte sector, so it is not a disc image."
        case .notSectorMultiple: "\(name) is not a whole number of 512-byte blocks, so it is not a disc image."
        case .protected: "\(name) is inside OSMates' library or image cache, which no machine reads as a disc."
        case .otherVolume:
            "\(name) is on another volume than the machine, and Apple Virtualization reads a disc only from the "
                + "machine's volume: copy it there first."
        case .missing: "\(name) is not there any more."
        case .unreadable(let reason): "\(name) cannot be read: \(reason)."
        case .askingPermission(let folder):
            "macOS is asking whether OSMates may read \(folder): answer it, then insert the disc again."
        case .notAllowed(let folder):
            "macOS keeps OSMates from reading \(folder): allow OSMates in System Settings > Privacy & Security > "
                + "Files & Folders, then try again."
        }
    }
}

extension DiscRefusal: CustomStringConvertible {
    // The reason without the file's name, as an event's.
    public var description: String {
        switch self {
        case .link: "the path is a link or goes through one"
        case .notRegular: "it is not a file"
        case .tooSmall: "it holds less than one \(DiscFile.sectorSize)-byte sector"
        case .notSectorMultiple: "it is not a whole number of 512-byte blocks"
        case .protected: "it is inside OSMates' library or image cache"
        case .otherVolume: "it is on another volume than the machine"
        case .missing: "it is not there"
        case .unreadable(let reason): "it cannot be read: \(reason)"
        case .askingPermission(let folder): "macOS is asking whether OSMates may read \(folder)"
        case .notAllowed(let folder): "macOS keeps OSMates from reading \(folder)"
        }
    }
}

// Whole 512-byte blocks are what Virtualization.framework asks of any image.
public enum DiscFile {
    public static let sectorSize = 2048

    public static func check(size: UInt64) throws(DiscRefusal) {
        guard size >= UInt64(sectorSize) else { throw .tooSmall }
        guard size % 512 == 0 else { throw .notSectorMultiple }
    }

    public static func name(of disc: URL) -> String {
        disc.lastPathComponent
    }
}

public enum DiscDriveError: Error, Equatable, Sendable {
    case noSuchDrive(Int)
    case required(Int)
    case notAFilePath(String)
    case tooMany(Int)
}

extension DiscDriveError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .noSuchDrive(let drive): "It has no disc drive \(drive)."
        case .required(let drive): "Drive \(drive) holds OSMates' own disc, which stays in."
        case .notAFilePath(let path): "\(path) is not the absolute path of a file."
        case .tooMany(let count): "A machine has at most \(DiscDrive.most) disc drives, not \(count)."
        }
    }
}

public enum DiscNotNow: String, Codable, Hashable, Sendable, CaseIterable {
    // Its saved memory holds the drive as it was.
    case suspended
    case paused
    case starting
    case stopping
    case creating
    // No config.json keeps a disc for its next start.
    case fromSpecFile
    // A Linux machine without a display that started without a disc has no USB controller for one in this run.
    case atStart
    case changing
}

extension DiscRefusal: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case link, notRegular, tooSmall, notSectorMultiple, protected, otherVolume, missing, unreadable
        case askingPermission, notAllowed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .link: .link
        case .notRegular: .notRegular
        case .tooSmall: .tooSmall
        case .notSectorMultiple: .notSectorMultiple
        case .protected: .protected
        case .otherVolume: .otherVolume
        case .missing: .missing
        case .unreadable: .unreadable
        case .askingPermission: .askingPermission
        case .notAllowed: .notAllowed
        }
    }
}
