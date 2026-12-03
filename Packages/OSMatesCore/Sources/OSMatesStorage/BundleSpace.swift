import Darwin
import Foundation
import OSMatesDomain

// A folder's space as du counts it, from fts(3)'s lstat of each entry: no file is opened, so a disk that
// Virtualization.framework holds locked is read like any other (ADR-0124 points 1 and 5).
public enum BundleSpace {
    public enum Step: Equatable, Sendable {
        case add, skip, fail
    }

    private struct Link: Hashable {
        var device: Int32
        var inode: UInt64
    }

    // A machine's bundle added up entry by entry in fts(3)'s order, with each snapshot's part; a staged snapshot counts
    // in the bundle only. Virtualization.framework's clones of discs count nothing: their blocks are the person's file's
    // (ADR-0152).
    public struct Totals {
        private let snapshotsFolder: String
        private let discsFolder: String
        private var bundle = SpaceUsage()
        private var snapshots: [SnapshotSpace] = []
        private var inSnapshots = false
        private var inDiscs = false
        private var current: Int?

        public init(snapshotsFolder: String, discsFolder: String = "discs") {
            self.snapshotsFolder = snapshotsFolder
            self.discsFolder = discsFolder
        }

        public var space: MachineSpace { MachineSpace(bundle: bundle, snapshots: snapshots) }

        // A folder that went before it was read ends as FTS_DNR, with no FTS_DP after it.
        public mutating func add(_ info: Int32, level: Int, name: @autoclosure () -> String, usage: SpaceUsage?) {
            switch (info, level) {
            case (FTS_DP, 1), (FTS_DNR, 1):
                inSnapshots = false
                inDiscs = false
            case (FTS_DP, 2):
                current = nil
            case (FTS_DNR, 2):
                // A snapshot deleted during the walk is no snapshot.
                if current != nil { snapshots.removeLast() }
                current = nil
            case (FTS_D, 1):
                inSnapshots = name() == snapshotsFolder
                inDiscs = name() == discsFolder
            case (FTS_D, 2) where inSnapshots:
                if let id = UUID(uuidString: name()) {
                    snapshots.append(SnapshotSpace(id: id, usage: SpaceUsage()))
                    current = snapshots.count - 1
                }
            default:
                break
            }
            guard let usage, !inDiscs else { return }
            bundle += usage
            if let current {
                snapshots[current].usage += usage
            }
        }
    }

    public static func measure(_ folder: URL) -> MachineSpace? {
        var totals = Totals(
            snapshotsFolder: MachineBundle(url: folder).snapshots.lastPathComponent,
            discsFolder: MachineBundle(url: folder).discs.lastPathComponent)
        let walked = walk(folder) { entry, usage in
            totals.add(
                Int32(entry.pointee.fts_info), level: Int(entry.pointee.fts_level), name: name(of: entry), usage: usage)
        }
        return walked ? totals.space : nil
    }

    // One snapshot's folder.
    public static func measureSnapshot(_ folder: URL) -> SpaceUsage? {
        var total = SpaceUsage()
        let walked = walk(folder) { _, usage in
            if let usage { total += usage }
        }
        return walked ? total : nil
    }

    // An entry that went during the walk, as a file a running machine replaces or a snapshot's folder its commit
    // renames, is skipped; the folder itself gone, or any entry that cannot be read, leaves the figure unknown.
    public static func step(_ info: Int32, errno: Int32, level: Int) -> Step {
        switch info {
        case FTS_D, FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT: .add
        case FTS_NS, FTS_DNR: errno == ENOENT && level > 0 ? .skip : .fail
        case FTS_ERR: .fail
        default: .skip
        }
    }

    // `visit` gets every entry, with what it adds or nil; false when the walk failed.
    private static func walk(
        _ folder: URL, visit: (UnsafeMutablePointer<FTSENT>, SpaceUsage?) -> Void
    ) -> Bool {
        guard let path = strdup(folder.path) else { return false }
        defer { free(path) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [path, nil]
        guard let stream = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return false }
        defer { fts_close(stream) }
        var links: Set<Link> = []
        while true {
            errno = 0
            guard let entry = fts_read(stream) else { return errno == 0 }
            let info = Int32(entry.pointee.fts_info)
            switch step(info, errno: entry.pointee.fts_errno, level: Int(entry.pointee.fts_level)) {
            case .fail:
                return false
            case .skip:
                visit(entry, nil)
            case .add:
                let status = entry.pointee.fts_statp.pointee
                // du counts a file with several names once.
                if info != FTS_D, status.st_nlink > 1,
                    !links.insert(Link(device: status.st_dev, inode: status.st_ino)).inserted
                {
                    visit(entry, nil)
                    continue
                }
                visit(
                    entry,
                    SpaceUsage(
                        logical: UInt64(max(status.st_size, 0)), allocated: UInt64(max(status.st_blocks, 0)) * 512))
            }
        }
    }

    private static func name(of entry: UnsafeMutablePointer<FTSENT>) -> String {
        String(cString: entry.pointee.fts_path).split(separator: "/").last.map(String.init) ?? ""
    }
}
