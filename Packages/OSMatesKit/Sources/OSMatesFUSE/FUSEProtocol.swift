import Darwin

// Linux's FUSE 7.31 as a virtio-fs device carries it (include/uapi/linux/fuse.h), little-endian, with Linux's flags,
// modes and error numbers.
enum FUSE {
    static let major: UInt32 = 7
    static let minor: UInt32 = 31
    static let rootID: UInt64 = 1
    static let inHeaderSize = 40
    static let outHeaderSize = 16
    static let attributesSize = 88
    static let entrySize = 40 + attributesSize
    static let direntHeaderSize = 24

    static func isDots(_ name: [UInt8]) -> Bool {
        name == [0x2E] || name == [0x2E, 0x2E]
    }

    enum Opcode: UInt32 {
        case lookup = 1
        case forget = 2
        case getattr = 3
        case setattr = 4
        case readlink = 5
        case symlink = 6
        case mknod = 8
        case mkdir = 9
        case unlink = 10
        case rmdir = 11
        case rename = 12
        case link = 13
        case open = 14
        case read = 15
        case write = 16
        case statfs = 17
        case release = 18
        case fsync = 20
        case flush = 25
        case initialize = 26
        case opendir = 27
        case readdir = 28
        case releasedir = 29
        case fsyncdir = 30
        case create = 35
        case interrupt = 36
        case destroy = 38
        case batchForget = 42
        case fallocate = 43
        case readdirplus = 44
        case rename2 = 45
    }

    // INIT flags the server takes when the driver asks for them.
    enum InitFlag {
        static let atomicTruncate: UInt32 = 1 << 3
        static let bigWrites: UInt32 = 1 << 5
        static let readdirplus: UInt32 = 1 << 13
        static let maximumPages: UInt32 = 1 << 22
        static let supported = atomicTruncate | bigWrites | readdirplus | maximumPages
    }

    // fuse_setattr_in.valid.
    enum SetAttribute {
        static let mode: UInt32 = 1 << 0
        static let uid: UInt32 = 1 << 1
        static let gid: UInt32 = 1 << 2
        static let size: UInt32 = 1 << 3
        static let accessTime: UInt32 = 1 << 4
        static let modificationTime: UInt32 = 1 << 5
        static let handle: UInt32 = 1 << 6
        static let accessTimeNow: UInt32 = 1 << 7
        static let modificationTimeNow: UInt32 = 1 << 8
    }

    static let getattrHandle: UInt32 = 1
    // RENAME2 flags.
    static let renameNoReplace: UInt32 = 1
    static let renameExchange: UInt32 = 2
    // FALLOCATE modes.
    static let keepSize: UInt32 = 1
    static let punchHole: UInt32 = 2
}

// Linux's open flags, which are the same on every architecture but for O_DIRECTORY and the like, which the server
// does not read: a node's type says what it is.
enum LinuxOpenFlags {
    static let accessMode: UInt32 = 0o3
    static let create: UInt32 = 0o100
    static let exclusive: UInt32 = 0o200
    static let truncate: UInt32 = 0o1000
    static let append: UInt32 = 0o2000
    static let dataSync: UInt32 = 0o10000
    static let sync: UInt32 = 0o4000000

    static func darwin(_ flags: UInt32) -> Int32 {
        var darwin = Int32(flags & accessMode)
        if flags & create != 0 { darwin |= O_CREAT }
        if flags & exclusive != 0 { darwin |= O_EXCL }
        if flags & truncate != 0 { darwin |= O_TRUNC }
        if flags & append != 0 { darwin |= O_APPEND }
        if flags & sync == sync {
            darwin |= O_SYNC
        } else if flags & dataSync != 0 {
            darwin |= O_DSYNC
        }
        return darwin
    }

    static func writes(_ flags: UInt32) -> Bool {
        flags & accessMode != UInt32(O_RDONLY) || flags & truncate != 0
    }
}

// Error numbers as Linux has them. Windows' virtiofs.exe tells apart only a few, the rest it shows as a general
// failure, so the server picks among those where it can: EACCES for a change it refuses shows as Access denied.
enum LinuxErrno {
    static let notPermitted: Int32 = 1
    static let noEntry: Int32 = 2
    static let inputOutput: Int32 = 5
    static let badHandle: Int32 = 9
    static let accessDenied: Int32 = 13
    static let exists: Int32 = 17
    static let crossDevice: Int32 = 18
    static let notDirectory: Int32 = 20
    static let isDirectory: Int32 = 21
    static let invalid: Int32 = 22
    static let tooManyNodes: Int32 = 23
    static let tooManyFiles: Int32 = 24
    static let nameTooLong: Int32 = 36
    static let notImplemented: Int32 = 38
    static let notEmpty: Int32 = 39
    static let loop: Int32 = 40
    static let protocolError: Int32 = 71
    static let notSupported: Int32 = 95

    // Darwin and Linux agree on 1 to 34 but for EDEADLK, 11 on Darwin, which Linux numbers 35 and where it has
    // EAGAIN.
    static func of(darwin errno: Int32) -> Int32 {
        switch errno {
        case EDEADLK: 35
        case 1...34: errno
        case EAGAIN: 11
        case ELOOP: loop
        case ENAMETOOLONG: nameTooLong
        case ENOTEMPTY: notEmpty
        case EDQUOT: 122
        case ESTALE: 116
        case ENOSYS: notImplemented
        case ENOTSUP, EOPNOTSUPP: notSupported
        case EOVERFLOW: 75
        case ENOATTR, ENODATA: 61
        case EILSEQ: 84
        default: inputOutput
        }
    }
}

// A request's or a reply's fields, read and written in place with bounds checks.
struct FUSEReader {
    let bytes: UnsafeRawBufferPointer
    private(set) var offset = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }

    mutating func u32() throws(FUSEFailure) -> UInt32 {
        guard remaining >= 4 else { throw .invalid }
        defer { offset += 4 }
        return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    mutating func u64() throws(FUSEFailure) -> UInt64 {
        guard remaining >= 8 else { throw .invalid }
        defer { offset += 8 }
        return UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    mutating func skip(_ count: Int) throws(FUSEFailure) {
        guard remaining >= count else { throw .invalid }
        offset += count
    }

    // A name that ends with NUL inside the request: one component, never empty, `.`, `..` or with a slash.
    // Only LOOKUP takes `.` and `..`, as virtiofs.exe looks a volume's root up as `.`.
    mutating func name(dots: Bool = false) throws(FUSEFailure) -> [UInt8] {
        let rest = bytes[offset...]
        guard let end = rest.firstIndex(of: 0) else { throw .invalid }
        let name = [UInt8](bytes[offset..<end])
        offset = end + 1
        guard !name.isEmpty, !name.contains(0x2F), dots || !FUSE.isDots(name) else { throw .invalid }
        guard name.count <= Int(NAME_MAX) else { throw .nameTooLong }
        return name
    }

    mutating func data(_ count: Int) throws(FUSEFailure) -> UnsafeRawBufferPointer {
        guard count >= 0, remaining >= count else { throw .invalid }
        defer { offset += count }
        return UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count])
    }
}

// A reply's payload, written little-endian.
struct FUSEWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u16(_ value: UInt16) {
        withUnsafeBytes(of: value.littleEndian) { bytes += $0 }
    }

    mutating func u32(_ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { bytes += $0 }
    }

    mutating func u64(_ value: UInt64) {
        withUnsafeBytes(of: value.littleEndian) { bytes += $0 }
    }

    mutating func append(_ other: [UInt8]) {
        bytes += other
    }

    mutating func zeros(_ count: Int) {
        bytes += repeatElement(0, count: count)
    }

    // Pads to the next multiple of 8, as dirents are.
    mutating func align() {
        zeros((8 - bytes.count % 8) % 8)
    }
}

// What a request fails with, as Linux numbers it.
struct FUSEFailure: Error, Equatable {
    var errno: Int32

    static let invalid = FUSEFailure(errno: LinuxErrno.invalid)
    static let nameTooLong = FUSEFailure(errno: LinuxErrno.nameTooLong)
    static let noEntry = FUSEFailure(errno: LinuxErrno.noEntry)
    static let accessDenied = FUSEFailure(errno: LinuxErrno.accessDenied)
    static let notPermitted = FUSEFailure(errno: LinuxErrno.notPermitted)
    static let notDirectory = FUSEFailure(errno: LinuxErrno.notDirectory)
    static let isDirectory = FUSEFailure(errno: LinuxErrno.isDirectory)
    static let badHandle = FUSEFailure(errno: LinuxErrno.badHandle)
    static let crossDevice = FUSEFailure(errno: LinuxErrno.crossDevice)
    static let exists = FUSEFailure(errno: LinuxErrno.exists)
    static let tooManyNodes = FUSEFailure(errno: LinuxErrno.tooManyNodes)
    static let tooManyFiles = FUSEFailure(errno: LinuxErrno.tooManyFiles)
    static let notImplemented = FUSEFailure(errno: LinuxErrno.notImplemented)
    static let notSupported = FUSEFailure(errno: LinuxErrno.notSupported)
    static let loop = FUSEFailure(errno: LinuxErrno.loop)
    static let inputOutput = FUSEFailure(errno: LinuxErrno.inputOutput)
    static let protocolError = FUSEFailure(errno: LinuxErrno.protocolError)

    // The calling thread's errno.
    static var system: FUSEFailure {
        FUSEFailure(errno: LinuxErrno.of(darwin: Darwin.errno))
    }
}

// struct fuse_attr, from a host file's stat with the guest's inode number.
struct FUSEAttributes {
    var inode: UInt64
    var size: UInt64 = 0
    var blocks: UInt64 = 0
    var accessTime = timespec()
    var modificationTime = timespec()
    var changeTime = timespec()
    var mode: UInt32
    var linkCount: UInt32 = 1
    var uid: UInt32
    var gid: UInt32
    var blockSize: UInt32 = 4096

    init(inode: UInt64, mode: UInt32, uid: UInt32, gid: UInt32) {
        self.inode = inode
        self.mode = mode
        self.uid = uid
        self.gid = gid
    }

    init(_ status: stat, inode: UInt64) {
        self.inode = inode
        size = UInt64(max(status.st_size, 0))
        blocks = UInt64(max(status.st_blocks, 0))
        accessTime = status.st_atimespec
        modificationTime = status.st_mtimespec
        changeTime = status.st_ctimespec
        mode = UInt32(status.st_mode)
        linkCount = UInt32(status.st_nlink)
        uid = status.st_uid
        gid = status.st_gid
        blockSize = UInt32(max(status.st_blksize, 0))
    }

    func write(into writer: inout FUSEWriter) {
        writer.u64(inode)
        writer.u64(size)
        writer.u64(blocks)
        for time in [accessTime, modificationTime, changeTime] {
            writer.u64(UInt64(bitPattern: Int64(time.tv_sec)))
        }
        for time in [accessTime, modificationTime, changeTime] {
            writer.u32(UInt32(truncatingIfNeeded: time.tv_nsec))
        }
        writer.u32(mode)
        writer.u32(linkCount)
        writer.u32(uid)
        writer.u32(gid)
        writer.u32(0)
        writer.u32(blockSize)
        writer.u32(0)
    }

    // The dirent type, DT_*, which Linux and Darwin number alike.
    var directoryType: UInt32 { (mode & UInt32(S_IFMT)) >> 12 }
}
