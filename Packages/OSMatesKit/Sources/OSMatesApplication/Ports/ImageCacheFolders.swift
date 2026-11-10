import Foundation
import OSMatesDomain

// A folder the person chose for the image cache, found again as a library on another volume is: by a plain bookmark
// that resolves onto its own volume, else by its path under that volume (ADR-0068, ADR-0159).
public struct ImageCacheFolder: Codable, Hashable, Sendable {
    public var path: String
    public var bookmark: Data
    public var volumeID: String
    public var volumeName: String
    // Its path under its volume's mount point.
    public var pathOnVolume: String

    public init(path: String, bookmark: Data, volumeID: String, volumeName: String, pathOnVolume: String) {
        self.path = path
        self.bookmark = bookmark
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.pathOnVolume = pathOnVolume
    }
}

// Where the person keeps the image cache, and a move of it that has not ended.
public struct ImageCacheRecord: Codable, Hashable, Sendable {
    // Nil for the default folder.
    public var folder: ImageCacheFolder?
    public var move: Move?

    public struct Move: Codable, Hashable, Sendable {
        // Nil for the default folder.
        public var to: ImageCacheFolder?
        // The folders whose images go.
        public var from: [String]
        // Every copy is whole and `folder` is `to`: what is left are renames and removals, which the next use of the
        // cache finishes.
        public var committed: Bool

        public init(to: ImageCacheFolder?, from: [String], committed: Bool) {
            self.to = to
            self.from = from
            self.committed = committed
        }
    }

    public init(folder: ImageCacheFolder? = nil, move: Move? = nil) {
        self.folder = folder
        self.move = move
    }
}

// osmatesd's record of where the image cache is, written whole.
public protocol ImageCacheSettings: Sendable {
    var imageCache: ImageCacheRecord { get }
    func setImageCache(_ record: ImageCacheRecord)
}

// What a folder holds of the image cache: its entries, each a folder with its record, and its partial downloads.
// Anything else in it but hidden files is the person's.
public struct ImageCacheSurvey: Hashable, Sendable {
    // What its images and partial downloads take on disk.
    public var size: UInt64
    public var items: Int
    public var holdsOtherFiles: Bool
    // iCloud Drive syncs it.
    public var isInICloud: Bool

    public init(size: UInt64 = 0, items: Int = 0, holdsOtherFiles: Bool = false, isInICloud: Bool = false) {
        self.size = size
        self.items = items
        self.holdsOtherFiles = holdsOtherFiles
        self.isInICloud = isInICloud
    }
}

// The files of the image cache's folders (ADR-0068). A move copies each item beside its place on the other volume,
// read back and compared, and commits once every copy is whole: then the copies take their names and the items they
// came from go. Within one volume an item is renamed at the commit.
public protocol ImageCacheFiles: Sendable {
    // What `folder` holds; nil when there is no such folder.
    func survey(_ folder: URL) throws -> ImageCacheSurvey?
    // What a copy of `source`'s items into `target` writes: the items `target` has no whole copy of yet, none within
    // one volume.
    func copySize(from source: URL, to target: URL) throws -> UInt64
    // Copies `source`'s items into `target`, each beside its place; a copy an earlier move left whole is kept while its
    // item is unchanged, and an item `target` holds already is not copied. Nothing within one volume.
    func copy(from source: URL, to target: URL, progress: @escaping @Sendable (MoveProgress) -> Void) async throws
    // Puts the copies in place, or renames the items within one volume, then removes the items of `source` that
    // `target` holds. Run again, it finishes what is left.
    func commit(from source: URL, to target: URL) throws
    // The copies a cut move left in `folder`.
    func discardCopies(in folder: URL)
    // Makes the folder; its parent must exist.
    func makeFolder(_ folder: URL) throws
    // The room on the folder's volume, for data the person asked to store.
    func room(at folder: URL) throws -> LibraryVolume
}
