import Foundation

// Where the image cache keeps what new machines start from: the folder the person chose, or by default
// ~/Library/Caches/OSMates/Images. While the chosen folder can't be reached, downloads go to the default folder
// (ADR-0068).
public struct ImageCacheStatus: Codable, Hashable, Sendable {
    // The folder the person chose, or the default one.
    public var folder: String
    public var isDefault: Bool
    // The name of the folder's volume, as it was last attached.
    public var volume: String
    // Why the chosen folder isn't used now; nil while it is.
    public var absence: ImageCacheAbsence?
    // Where downloads go now: `folder`, or the default folder while the chosen one is absent.
    public var downloadsTo: String
    // What the cache's images and partial downloads take there.
    public var size: UInt64
    // What the default folder still holds while the cache is elsewhere, which the next move takes along.
    public var leftInDefault: UInt64?
    // The folder a cut move was going to: moving there again goes on from the copies it made.
    public var unfinishedMove: String?
    // The job that moves the cache now.
    public var movingJob: JobID?

    public init(
        folder: String, isDefault: Bool, volume: String, absence: ImageCacheAbsence? = nil, downloadsTo: String,
        size: UInt64, leftInDefault: UInt64? = nil, unfinishedMove: String? = nil, movingJob: JobID? = nil
    ) {
        self.folder = folder
        self.isDefault = isDefault
        self.volume = volume
        self.absence = absence
        self.downloadsTo = downloadsTo
        self.size = size
        self.leftInDefault = leftInDefault
        self.unfinishedMove = unfinishedMove
        self.movingJob = movingJob
    }

    // One line for the person, with the absence first.
    public var summary: String {
        let size = size.formatted(.byteCount(style: .file))
        guard let absence else { return "\(folder), on \(volume), holds \(size)." }
        return "\(absence.sentence(folder: folder, volume: volume)) Downloads go to \(downloadsTo) until it's back."
    }
}

public enum ImageCacheAbsence: String, Codable, Hashable, Sendable, CaseIterable {
    // The folder's volume isn't attached.
    case notAttached
    // Its volume is attached, and neither the folder nor the folder that held it is there.
    case missing

    public func sentence(folder: String, volume: String) -> String {
        switch self {
        case .notAttached: "\(volume) isn't attached."
        case .missing: "\(folder) is gone from \(volume)."
        }
    }
}

// What the cache's folders hold, which a move between them tells from the person's files.
public enum ImageCacheLayout {
    // Each entry is a folder that holds its record.
    public static let recordName = "image.json"
    // A partial download, which the next download of its image resumes with HTTP Range.
    public static let partialExtension = "download"
}

// Moves the image cache's images to a folder of the person's, or back to the default folder.
public struct ImageCacheMoveRequest: Codable, Hashable, Sendable {
    // An absolute path; nil for the default folder.
    public var folder: String?

    public init(folder: String?) {
        self.folder = folder
    }
}

public struct ImageCacheMoveResult: Codable, Hashable, Sendable {
    public var status: ImageCacheStatus
    // What the move copied onto another volume; a move within one volume renames.
    public var copiedBytes: UInt64
    // The images and partial downloads that moved.
    public var items: Int
    // A volume that isn't attached, whose images stay on it.
    public var leftOn: String?

    public init(status: ImageCacheStatus, copiedBytes: UInt64, items: Int, leftOn: String? = nil) {
        self.status = status
        self.copiedBytes = copiedBytes
        self.items = items
        self.leftOn = leftOn
    }
}

// Why the image cache can't go to a folder now, or can't move now (ADR-0068).
public enum ImageCacheProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    case notAFolder(folder: String)
    case volume(VolumeRefusal, volume: String, format: String?)
    // Files of the person's are in it, which a move could mix with or take along.
    case holdsOtherFiles(folder: String)
    case inICloud(folder: String)
    // A library, OSMates' own folders, or a folder in or holding one.
    case osmatesFolder(folder: String)
    // A machine's guest could change the images later machines start from.
    case shared(folder: String, machine: String)
    case downloading
    case creating(machine: String)
    case moving

    public var explanation: Explanation {
        switch self {
        case .notAFolder(let folder):
            Explanation(
                problem: "\(folder) is not a folder on this Mac.", suggestion: "Choose a folder, or where to make one.",
                kind: .wrongInput)
        case .volume(let refusal, let volume, let format):
            Explanation(
                problem: Self.reason(refusal, volume: volume, format: format),
                suggestion: refusal == .notAttached
                    ? "Attach it, then try again." : "Choose a folder on an APFS volume attached to this Mac.",
                kind: refusal == .notAttached ? .temporary : .wrongInput)
        case .holdsOtherFiles(let folder):
            Explanation(
                problem: "\(folder) holds other files.", suggestion: "Choose an empty folder, or make a new one.",
                kind: .wrongInput)
        case .inICloud(let folder):
            Explanation(
                problem: "\(folder) is in iCloud Drive, which would upload every image.",
                suggestion: "Choose a folder outside iCloud Drive.", kind: .wrongInput)
        case .osmatesFolder(let folder):
            Explanation(
                problem: "\(folder) is in or holds OSMates' own folders.", suggestion: "Choose a folder outside them.",
                kind: .wrongInput)
        case .shared(let folder, let machine):
            Explanation(
                problem: "\(folder) is in or holds a folder \(machine) shares, whose guest could then change the "
                    + "images new machines start from.",
                suggestion: "Choose a folder no machine shares.", kind: .wrongInput)
        case .downloading:
            Explanation(
                problem: "The image cache is downloading or unpacking an image.",
                suggestion: "Try again once it's done.", kind: .temporary)
        case .creating(let machine):
            Explanation(
                problem: "\(machine) is being created from the image cache.",
                suggestion: "Try again once its creation ends.", kind: .temporary)
        case .moving:
            Explanation(
                problem: "The image cache is moving to another folder.", suggestion: "Try again once it has moved.",
                kind: .temporary)
        }
    }

    public var description: String {
        explanation.description
    }

    private static func reason(_ refusal: VolumeRefusal, volume: String, format: String?) -> String {
        switch refusal {
        case .notAPFS:
            "\(volume) is \(MachineVolume.spoken(format: format)), and the image cache needs an APFS volume, which "
                + "keeps its disk images sparse and lets new machines clone them."
        case .notLocal: "\(volume) is a network volume, and the image cache needs a volume attached to this Mac."
        case .readOnly, .notAttached: refusal.reason(volume: volume, format: format)
        }
    }
}

extension ImageCacheProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case notAFolder, volume, holdsOtherFiles, inICloud, osmatesFolder, shared, downloading, creating, moving
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .notAFolder: .notAFolder
        case .volume: .volume
        case .holdsOtherFiles: .holdsOtherFiles
        case .inICloud: .inICloud
        case .osmatesFolder: .osmatesFolder
        case .shared: .shared
        case .downloading: .downloading
        case .creating: .creating
        case .moving: .moving
        }
    }
}
