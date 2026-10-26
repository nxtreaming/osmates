import Darwin
import Foundation
import OSMatesDomain

// The file server behind a machine's virtio-fs device (ADR-0043): Linux's FUSE 7.31 over the machine's shares, under
// a read-only root that holds one folder per share. The guest is untrusted: a node is its share, its parent, its name
// and the identity the host gave it, every open is one name under a directory's descriptor without following a link,
// and only regular files and directories are opened.
public final class FUSEServer: @unchecked Sendable {
    // Everything below `lock` is guarded by it. The device calls from one queue; the runner changes the shares from
    // another.

    public struct Limits: Sendable {
        // virtiofs.exe forgets a node only once it deleted its file, its service stops or the guest restarts.
        public var nodes: Int
        public var handles: Int
        public var directoryDescriptors: Int

        public init(nodes: Int = 262_144, handles: Int = 4096, directoryDescriptors: Int = 1024) {
            self.nodes = nodes
            self.handles = handles
            self.directoryDescriptors = directoryDescriptors
        }
    }

    public static let maximumWrite = 1 << 20
    public static let maximumPages = maximumWrite / 4096
    // A WRITE of `maximumWrite`, the largest request; RENAME2's two names are far smaller.
    public static let maximumRequest = FUSE.inHeaderSize + 40 + maximumWrite
    // A READ of `maximumWrite`; READDIR fills no more.
    public static let maximumReply = FUSE.outHeaderSize + maximumWrite
    static let validity: UInt64 = 1
    static let maximumReadahead: UInt32 = 1 << 20

    private let lock = NSLock()
    private let limits: Limits
    private let uid = getuid()
    private let gid = getgid()
    private var started = timespec()
    private var isInitialized = false
    private var shares: [UInt64: Share] = [:]
    private var nextShare: UInt64 = 1
    // Folders no share may hold or be inside, as their volumes name them.
    private var protected: [URL] = []
    private var nodes: [UInt64: Node] = [:]
    private var names: [NodeKey: UInt64] = [:]
    // Nodes whose name went to another file or away, which the guest may still hold.
    private var orphans: Set<UInt64> = []
    private var nextNode: UInt64 = FUSE.rootID + 1
    private var directories: DescriptorCache
    private var handles: [UInt64: Handle] = [:]
    private var nextHandle: UInt64 = 1

    public init(limits: Limits = Limits()) {
        self.limits = limits
        directories = DescriptorCache(capacity: limits.directoryDescriptors)
        clock_gettime(CLOCK_REALTIME, &started)
    }

    deinit {
        endSession()
        for share in shares.values {
            close(share.descriptor)
        }
    }

    // MARK: - Shares

    // The shares the guest sees from now on, in the order given, each with why it is left out when the worker cannot
    // open its folder, or its folder holds or is inside one of `protected`, such as the machine library. A share
    // whose folder changed comes back as a new one: what the guest held of it is gone. New folders open before the
    // guest's requests wait: macOS may ask the person first.
    public func setShares(_ wanted: [SharedFolder], outside protected: [URL]) -> [ShareStatus] {
        let protected = protected.map(Self.volumePath)
        let kept = lock.withLock { shares.values.map(\.folder) }
        var opened: [String: Result<OpenedFolder, ShareProblem>] = [:]
        for folder in wanted where !kept.contains(where: { $0.name == folder.name && $0.folder == folder.folder }) {
            opened[folder.name] = Result { () throws(ShareProblem) in try Self.open(folder) }
        }
        return lock.withLock {
            self.protected = protected
            for (id, share) in shares {
                let isWanted = wanted.contains { $0.name == share.folder.name && $0.folder == share.folder.folder }
                if isWanted, Self.path(of: share.descriptor).map(isProtected) == true {
                    opened[share.folder.name] = .failure(.protected(share.folder.folder.path(percentEncoded: false)))
                    remove(id)
                } else if !isWanted {
                    remove(id)
                }
            }
            var statuses: [ShareStatus] = []
            for folder in wanted {
                if let id = shares.first(where: { $0.value.folder.name == folder.name })?.key {
                    shares[id]?.folder = folder
                    statuses.append(ShareStatus(share: folder))
                    continue
                }
                do throws(ShareProblem) {
                    guard let result = opened[folder.name] else {
                        throw .cannotOpen(folder.folder.path(percentEncoded: false), "it changed meanwhile")
                    }
                    try add(folder, try result.get())
                    statuses.append(ShareStatus(share: folder))
                } catch {
                    statuses.append(ShareStatus(share: folder, problem: error.description))
                }
            }
            return statuses
        }
    }

    // The check the file server makes of a share's folder, for Virtualization.framework's shares: its path on its
    // volume, which neither holds nor is inside one of `protected` or `others`, the paths of shares this one goes
    // with (ADR-0082). It opens the folder, so macOS asks the person here for one it guards.
    public static func checkFolder(_ share: SharedFolder, outside protected: [URL], others: [URL]) -> Result<
        URL, ShareCheckFailure
    > {
        let opened: OpenedFolder
        do throws(ShareProblem) {
            opened = try open(share)
        } catch {
            return .failure(ShareCheckFailure(description: error.description))
        }
        close(opened.descriptor)
        let path = share.folder.path(percentEncoded: false)
        if protected.map(volumePath).contains(where: { SharedFolder.overlap(opened.real, $0) }) {
            return .failure(ShareCheckFailure(description: ShareProblem.protected(path).description))
        }
        if others.contains(where: { SharedFolder.overlap(opened.real, $0) }) {
            return .failure(ShareCheckFailure(description: ShareProblem.overlapping(path).description))
        }
        return .success(opened.real)
    }

    // A share's folder, open, as the person's path leads to it, and its path on its volume.
    struct OpenedFolder {
        var descriptor: Int32
        var status: stat
        var real: URL
    }

    private func isProtected(_ real: URL) -> Bool {
        protected.contains { SharedFolder.overlap(real, $0) }
    }

    private static func open(_ folder: SharedFolder) throws(ShareProblem) -> OpenedFolder {
        let location = folder.folder.path(percentEncoded: false)
        let descriptor = Darwin.open(location, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw .cannotOpen(location, String(cString: strerror(errno))) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, let real = path(of: descriptor) else {
            let reason = String(cString: strerror(errno))
            close(descriptor)
            throw .cannotOpen(location, reason)
        }
        return OpenedFolder(descriptor: descriptor, status: status, real: real)
    }

    // Takes the descriptor, and closes it when the share cannot be.
    private func add(_ folder: SharedFolder, _ opened: OpenedFolder) throws(ShareProblem) {
        let others = shares.values.compactMap { Self.path(of: $0.descriptor) }
        let used = Set(shares.values.map(\.slot))
        let problem: ShareProblem? =
            if isProtected(opened.real) {
                .protected(folder.folder.path(percentEncoded: false))
            } else if others.contains(where: { SharedFolder.overlap(opened.real, $0) }) {
                .overlapping(folder.folder.path(percentEncoded: false))
            } else if used.count >= Int(UInt8.max) {
                .cannotOpen(folder.folder.path(percentEncoded: false), "too many shares")
            } else {
                nil
            }
        if let problem {
            close(opened.descriptor)
            throw problem
        }
        let slot = (1...UInt64(UInt8.max)).first { !used.contains($0) } ?? UInt64(UInt8.max)
        let id = nextShare
        nextShare += 1
        let node = nextNode
        nextNode += 1
        let name = Array(folder.name.utf8)
        nodes[node] = Node(
            share: id, parent: FUSE.rootID, name: name, device: UInt64(UInt32(bitPattern: opened.status.st_dev)),
            inode: opened.status.st_ino, kind: .directory, lookups: 0, isShareRoot: true)
        names[NodeKey(parent: FUSE.rootID, name: name)] = node
        shares[id] = Share(folder: folder, slot: slot, descriptor: opened.descriptor, node: node)
    }

    // Its files close, and its nodes go: what the guest still holds of it answers ENOENT.
    private func remove(_ id: UInt64) {
        guard let share = shares.removeValue(forKey: id) else { return }
        for (handle, entry) in handles where entry.share == id {
            handles[handle]?.close()
        }
        for (node, entry) in nodes where entry.share == id {
            directories.remove(node)
            nodes[node] = nil
        }
        names = names.filter { nodes[$0.value] != nil }
        orphans = orphans.filter { nodes[$0] != nil }
        close(share.descriptor)
    }

    // MARK: - Requests

    // Answers one request into `reply`, the room the driver left, and returns the reply's length: 0 for a request
    // that gets none, such as FORGET.
    public func handle(_ request: UnsafeRawBufferPointer, reply: UnsafeMutableRawBufferPointer) -> Int {
        lock.withLock { process(request, reply: reply) }
    }

    // A device reset, DESTROY or the machine's end: the guest's nodes and open files go, the shares stay.
    public func endSession() {
        lock.withLock { endSessionLocked() }
    }

    private func process(_ request: UnsafeRawBufferPointer, reply: UnsafeMutableRawBufferPointer) -> Int {
        var reader = FUSEReader(request)
        guard let length = try? reader.u32(), let opcode = try? reader.u32(), let unique = try? reader.u64(),
            let nodeID = try? reader.u64(), (try? reader.skip(16)) != nil
        else { return 0 }
        let operation = FUSE.Opcode(rawValue: opcode)
        if operation == .forget || operation == .batchForget || operation == .interrupt {
            if isInitialized, Int(length) <= request.count, length >= UInt32(FUSE.inHeaderSize) {
                let body = FUSEReader(UnsafeRawBufferPointer(rebasing: request[FUSE.inHeaderSize..<Int(length)]))
                forget(operation, node: nodeID, body)
            }
            return 0
        }
        guard reply.count >= FUSE.outHeaderSize else { return 0 }
        let room = UnsafeMutableRawBufferPointer(rebasing: reply[FUSE.outHeaderSize...])
        directories.beginRequest()
        let outcome: Result<Int, FUSEFailure>
        if length < UInt32(FUSE.inHeaderSize) || Int(length) > request.count {
            outcome = .failure(.invalid)
        } else if let operation {
            let body = FUSEReader(UnsafeRawBufferPointer(rebasing: request[FUSE.inHeaderSize..<Int(length)]))
            outcome = Result { () throws(FUSEFailure) -> Int in
                guard isInitialized || operation == .initialize else { throw .inputOutput }
                return try perform(operation, node: nodeID, body, into: room)
            }
        } else {
            outcome = .failure(.notImplemented)
        }
        let (payload, error) =
            switch outcome {
            case .success(let count): (count, Int32(0))
            case .failure(let failure): (0, -failure.errno)
            }
        let total = FUSE.outHeaderSize + payload
        reply.storeBytes(of: UInt32(total).littleEndian, toByteOffset: 0, as: UInt32.self)
        reply.storeBytes(of: error.littleEndian, toByteOffset: 4, as: Int32.self)
        reply.storeBytes(of: unique.littleEndian, toByteOffset: 8, as: UInt64.self)
        return total
    }

    private func perform(
        _ operation: FUSE.Opcode, node: UInt64, _ body: FUSEReader, into room: UnsafeMutableRawBufferPointer
    ) throws(FUSEFailure) -> Int {
        var body = body
        let payload: [UInt8]
        switch operation {
        case .initialize: payload = try initialize(&body)
        case .destroy:
            endSessionLocked()
            payload = []
        case .lookup: payload = try lookup(parent: node, name: body.name(dots: true))
        case .getattr: payload = try getattr(node, &body)
        case .setattr: payload = try setattr(node, &body)
        case .readlink: payload = try readlink(node)
        case .symlink, .link, .mknod:
            try writableDirectory(node)
            throw .notPermitted
        case .mkdir: payload = try mkdir(parent: node, &body)
        case .unlink: payload = try unlink(parent: node, name: body.name(), directory: false)
        case .rmdir: payload = try unlink(parent: node, name: body.name(), directory: true)
        case .rename:
            let target = try body.u64()
            payload = try rename(from: node, try body.name(), to: target, try body.name(), flags: 0)
        case .rename2:
            let target = try body.u64()
            let flags = try body.u32()
            try body.skip(4)
            payload = try rename(from: node, try body.name(), to: target, try body.name(), flags: flags)
        case .open: payload = try open(node, flags: body.u32())
        case .create: payload = try create(parent: node, &body)
        case .read: return try read(&body, into: room)
        case .write: payload = try write(&body)
        case .statfs: payload = try statfs(node)
        case .release, .releasedir:
            try release(body.u64())
            payload = []
        case .flush:
            _ = try openHandle(body.u64())
            payload = []
        case .fsync, .fsyncdir:
            try sync(body.u64())
            payload = []
        case .opendir: payload = try opendir(node)
        case .readdir: return try readdir(&body, plus: false, into: room)
        case .readdirplus: return try readdir(&body, plus: true, into: room)
        case .fallocate: payload = try fallocate(&body)
        case .forget, .batchForget, .interrupt: payload = []
        }
        guard payload.count <= room.count else { throw .inputOutput }
        room.copyBytes(from: payload)
        return payload.count
    }

    // MARK: - Session

    private func initialize(_ body: inout FUSEReader) throws(FUSEFailure) -> [UInt8] {
        let major = try body.u32()
        let minor = try body.u32()
        let readahead = try body.u32()
        let flags = try body.u32()
        guard major >= FUSE.major, major > FUSE.major || minor >= FUSE.minor else { throw .protocolError }
        endSessionLocked()
        isInitialized = major == FUSE.major
        var writer = FUSEWriter()
        writer.u32(FUSE.major)
        writer.u32(FUSE.minor)
        writer.u32(min(readahead, Self.maximumReadahead))
        let granted = flags & FUSE.InitFlag.supported
        writer.u32(granted)
        writer.u16(0)
        writer.u16(0)
        writer.u32(UInt32(Self.maximumWrite))
        writer.u32(1)
        writer.u16(granted & FUSE.InitFlag.maximumPages != 0 ? UInt16(Self.maximumPages) : 0)
        writer.u16(0)
        writer.zeros(32)
        return writer.bytes
    }

    private func endSessionLocked() {
        for var handle in handles.values {
            handle.close()
        }
        handles = [:]
        directories.removeAll()
        nodes = nodes.filter(\.value.isShareRoot).mapValues { node in
            var node = node
            node.lookups = 0
            return node
        }
        names = names.filter { nodes[$0.value] != nil }
        orphans = []
        isInitialized = false
    }

    // Takes back lookups; a node without any goes, but for a share's folder.
    private func forget(_ operation: FUSE.Opcode?, node: UInt64, _ body: FUSEReader) {
        var body = body
        if operation == .forget {
            if let count = try? body.u64() { forget(node, count) }
            return
        }
        guard operation == .batchForget, let count = try? body.u32(), (try? body.skip(4)) != nil else { return }
        for _ in 0..<count {
            guard let id = try? body.u64(), let lookups = try? body.u64() else { return }
            forget(id, lookups)
        }
    }

    private func forget(_ id: UInt64, _ count: UInt64) {
        guard var node = nodes[id] else { return }
        node.lookups -= min(count, node.lookups)
        guard node.lookups == 0, !node.isShareRoot else {
            nodes[id] = node
            return
        }
        let key = NodeKey(parent: node.parent, name: node.name)
        if names[key] == id { names[key] = nil }
        orphans.remove(id)
        directories.remove(id)
        nodes[id] = nil
    }

    // Takes a name from the node that had it, which the guest may still hold.
    private func unname(_ key: NodeKey) {
        if let id = names.removeValue(forKey: key) { orphans.insert(id) }
    }

    // Room for a new node. At the bound, the nodes whose name went to another file or away go first, unless a file
    // of them is open or a node below them is still known.
    private func makeRoomForNode() throws(FUSEFailure) {
        if nodes.count >= limits.nodes, !orphans.isEmpty {
            let held = Set(handles.values.map(\.node)).union(nodes.values.map(\.parent))
            for id in orphans where !held.contains(id) {
                orphans.remove(id)
                directories.remove(id)
                nodes[id] = nil
            }
        }
        guard nodes.count < limits.nodes else { throw .tooManyNodes }
    }

    // MARK: - Nodes

    private func node(_ id: UInt64) throws(FUSEFailure) -> Node {
        guard let node = nodes[id], shares[node.share] != nil else { throw .noEntry }
        return node
    }

    private func share(of node: Node) throws(FUSEFailure) -> Share {
        guard let share = shares[node.share] else { throw .noEntry }
        return share
    }

    // The guest's inode number: the share's slot above the host's, so that two shares on two volumes do not collide.
    private func inode(of node: Node) -> UInt64 {
        inode(node.inode, in: node.share)
    }

    private func inode(_ host: UInt64, in share: UInt64) -> UInt64 {
        (shares[share]?.slot ?? 0) << 56 | host & 0x00FF_FFFF_FFFF_FFFF
    }

    // An open descriptor of a directory node, from the cache, or opened again by name from the nearest directory
    // above it that has one, and gone if what has a name on the way now is another directory. Only the node's own
    // descriptor is kept, so a deep walk holds two at a time.
    private func directory(_ id: UInt64) throws(FUSEFailure) -> Int32 {
        var node = try node(id)
        guard node.kind == .directory else { throw .notDirectory }
        if node.isShareRoot { return try share(of: node).descriptor }
        if let descriptor = directories.descriptor(of: id) { return descriptor }
        var walk = [node]
        var seen: Set<UInt64> = [id]
        var base: Int32
        while true {
            let parentID = node.parent
            // The host may have moved directories the guest then renamed into one another.
            guard seen.insert(parentID).inserted else { throw .noEntry }
            node = try self.node(parentID)
            guard node.kind == .directory else { throw .notDirectory }
            if node.isShareRoot {
                base = try share(of: node).descriptor
                break
            }
            if let descriptor = directories.descriptor(of: parentID) {
                base = descriptor
                break
            }
            walk.append(node)
        }
        var current = base
        for (index, step) in walk.enumerated().reversed() {
            let descriptor = Self.withName(step.name) {
                openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let failure: FUSEFailure = errno == ELOOP ? .notDirectory : .system
            if current != base { close(current) }
            guard descriptor >= 0 else { throw failure }
            var status = stat()
            guard fstat(descriptor, &status) == 0, step.matches(status) else {
                close(descriptor)
                throw .noEntry
            }
            current = descriptor
            if index == 0 { directories.insert(descriptor, for: id) }
        }
        return current
    }

    // The descriptor of a node's parent and its name, once the name still has the node's identity.
    private func locate(_ node: Node) throws(FUSEFailure) -> (parent: Int32, status: stat) {
        let parent = try directory(node.parent)
        var status = stat()
        guard Self.withName(node.name, { fstatat(parent, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw .system
        }
        guard node.matches(status) else { throw .noEntry }
        return (parent, status)
    }

    // The node the parent's name has now: the one before when its identity is the same, a new one otherwise.
    private func entry(parent: UInt64, name: [UInt8], status: stat) throws(FUSEFailure) -> (id: UInt64, node: Node) {
        let parentNode = try node(parent)
        let key = NodeKey(parent: parent, name: name)
        if let id = names[key], var node = nodes[id], node.matches(status) {
            node.lookups += 1
            nodes[id] = node
            return (id, node)
        }
        try makeRoomForNode()
        unname(key)
        let id = nextNode
        nextNode += 1
        let node = Node(
            share: parentNode.share, parent: parent, name: name, device: UInt64(UInt32(bitPattern: status.st_dev)),
            inode: status.st_ino, kind: Node.Kind(status.st_mode), lookups: 1, isShareRoot: false)
        nodes[id] = node
        names[key] = id
        return (id, node)
    }

    private func attributes(of node: Node, _ status: stat) -> FUSEAttributes {
        attributes(status, inode: inode(of: node), share: node.share)
    }

    // A read-only share shows no write permission, which virtiofs.exe turns into FILE_ATTRIBUTE_READONLY and WinFsp
    // then refuses a delete by. The delete itself reaches the server only at cleanup, where its error is lost.
    private func attributes(_ status: stat, inode: UInt64, share: UInt64) -> FUSEAttributes {
        var attributes = FUSEAttributes(status, inode: inode)
        if shares[share]?.folder.readOnly == true { attributes.mode &= ~0o222 }
        return attributes
    }

    private var rootAttributes: FUSEAttributes {
        var attributes = FUSEAttributes(inode: FUSE.rootID, mode: UInt32(S_IFDIR) | 0o555, uid: uid, gid: gid)
        attributes.linkCount = 2
        attributes.accessTime = started
        attributes.modificationTime = started
        attributes.changeTime = started
        return attributes
    }

    private func entryReply(_ id: UInt64, _ attributes: FUSEAttributes) -> [UInt8] {
        var writer = FUSEWriter()
        writeEntry(id, attributes, into: &writer)
        return writer.bytes
    }

    private func writeEntry(_ id: UInt64, _ attributes: FUSEAttributes, into writer: inout FUSEWriter) {
        writer.u64(id)
        writer.u64(0)
        writer.u64(Self.validity)
        writer.u64(Self.validity)
        writer.u32(0)
        writer.u32(0)
        attributes.write(into: &writer)
    }

    // A node of a share the guest may change: the root and a read-only share answer EACCES, which Windows shows as
    // Access denied, where EROFS would be a general failure.
    @discardableResult
    private func writable(_ node: Node) throws(FUSEFailure) -> Share {
        let share = try share(of: node)
        guard !share.folder.readOnly else { throw .accessDenied }
        return share
    }

    private func writableDirectory(_ id: UInt64) throws(FUSEFailure) {
        guard id != FUSE.rootID else { throw .accessDenied }
        try writable(try node(id))
    }

    // MARK: - Lookups and attributes

    private func lookup(parent: UInt64, name: [UInt8]) throws(FUSEFailure) -> [UInt8] {
        if FUSE.isDots(name) {
            let id = name.count == 1 || parent == FUSE.rootID ? parent : try node(parent).parent
            return try lookupAgain(id, under: parent)
        }
        if parent == FUSE.rootID {
            guard let id = names[NodeKey(parent: FUSE.rootID, name: name)], var node = nodes[id] else {
                throw .noEntry
            }
            let share = try share(of: node)
            var status = stat()
            guard fstat(share.descriptor, &status) == 0 else { throw .system }
            node.lookups += 1
            nodes[id] = node
            return entryReply(id, attributes(of: node, status))
        }
        let descriptor = try directory(parent)
        var status = stat()
        guard Self.withName(name, { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw .system
        }
        let (id, node) = try entry(parent: parent, name: name, status: status)
        return entryReply(id, attributes(of: node, status))
    }

    private func lookupAgain(_ id: UInt64, under parent: UInt64) throws(FUSEFailure) -> [UInt8] {
        if parent != FUSE.rootID {
            guard try node(parent).kind == .directory else { throw .notDirectory }
        }
        if id == FUSE.rootID { return entryReply(id, rootAttributes) }
        let (node, status) = try status(of: id)
        nodes[id]?.lookups += 1
        return entryReply(id, attributes(of: node, status))
    }

    private func status(of id: UInt64) throws(FUSEFailure) -> (Node, stat) {
        let node = try node(id)
        var status = stat()
        if node.kind == .directory {
            guard fstat(try directory(id), &status) == 0 else { throw .system }
            return (node, status)
        }
        return (node, try locate(node).status)
    }

    private func attributeReply(_ attributes: FUSEAttributes) -> [UInt8] {
        var writer = FUSEWriter()
        writer.u64(Self.validity)
        writer.u32(0)
        writer.u32(0)
        attributes.write(into: &writer)
        return writer.bytes
    }

    private func getattr(_ id: UInt64, _ body: inout FUSEReader) throws(FUSEFailure) -> [UInt8] {
        let flags = try body.u32()
        try body.skip(4)
        let handleID = try body.u64()
        if id == FUSE.rootID { return attributeReply(rootAttributes) }
        if flags & FUSE.getattrHandle != 0, let handle = handles[handleID], handle.node == id {
            let node = try node(id)
            var status = stat()
            guard handle.descriptor >= 0 else { throw .noEntry }
            guard fstat(handle.descriptor, &status) == 0 else { throw .system }
            return attributeReply(attributes(of: node, status))
        }
        let (node, status) = try status(of: id)
        return attributeReply(attributes(of: node, status))
    }

    // Set-user-ID and set-group-ID bits are cleared, and the owner stays the worker's user.
    private func setattr(_ id: UInt64, _ body: inout FUSEReader) throws(FUSEFailure) -> [UInt8] {
        let valid = try body.u32()
        try body.skip(4)
        let handleID = try body.u64()
        let size = try body.u64()
        try body.skip(8)
        let accessTime = try body.u64()
        let modificationTime = try body.u64()
        try body.skip(8)
        let accessNanoseconds = try body.u32()
        let modificationNanoseconds = try body.u32()
        try body.skip(4)
        let mode = try body.u32()
        try body.skip(4)
        let newUID = try body.u32()
        let newGID = try body.u32()
        guard id != FUSE.rootID else { throw .accessDenied }
        let node = try node(id)
        try writable(node)
        var (_, status) = try self.status(of: id)
        if valid & FUSE.SetAttribute.uid != 0, newUID != status.st_uid { throw .notPermitted }
        if valid & FUSE.SetAttribute.gid != 0, newGID != status.st_gid { throw .notPermitted }
        let handle =
            valid & FUSE.SetAttribute.handle != 0 ? handles[handleID].flatMap { $0.node == id ? $0 : nil } : nil
        if valid & FUSE.SetAttribute.mode != 0 {
            let permissions = mode_t(mode & 0o777)
            if node.kind == .directory {
                guard fchmod(try directory(id), permissions) == 0 else { throw .system }
            } else {
                let parent = try locate(node).parent
                guard Self.withName(node.name, { fchmodat(parent, $0, permissions, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                    throw .system
                }
            }
        }
        if valid & FUSE.SetAttribute.size != 0 {
            guard node.kind == .file else { throw node.kind == .directory ? .isDirectory : .invalid }
            if let handle, handle.isWritable, handle.descriptor >= 0 {
                guard ftruncate(handle.descriptor, off_t(clamping: size)) == 0 else { throw .system }
            } else {
                let descriptor = try openFile(node, flags: O_WRONLY)
                defer { close(descriptor) }
                guard ftruncate(descriptor, off_t(clamping: size)) == 0 else { throw .system }
            }
        }
        // Windows gives times in 100 ns: one that equals the file's at that precision, as the agent's replay of a Mac
        // change sets it, is left as it is, so that the Mac's file keeps its nanoseconds (ADR-0082).
        let times =
            [
                (
                    FUSE.SetAttribute.accessTime, FUSE.SetAttribute.accessTimeNow, accessTime, accessNanoseconds,
                    status.st_atimespec
                ),
                (
                    FUSE.SetAttribute.modificationTime, FUSE.SetAttribute.modificationTimeNow, modificationTime,
                    modificationNanoseconds, status.st_mtimespec
                ),
            ].map { set, now, seconds, nanoseconds, current in
                if valid & now != 0 { return timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW)) }
                if valid & set != 0 {
                    let given = timespec(tv_sec: Int(Int64(bitPattern: seconds)), tv_nsec: Int(nanoseconds))
                    if given.tv_sec == current.tv_sec, given.tv_nsec == current.tv_nsec / 100 * 100 {
                        return timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
                    }
                    return given
                }
                return timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
            }
        if times.contains(where: { $0.tv_nsec != Int(UTIME_OMIT) }) {
            if node.kind == .directory {
                guard futimens(try directory(id), times) == 0 else { throw .system }
            } else {
                let parent = try locate(node).parent
                guard Self.withName(node.name, { utimensat(parent, $0, times, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                    throw .system
                }
            }
        }
        (_, status) = try self.status(of: id)
        return attributeReply(attributes(of: node, status))
    }

    private func readlink(_ id: UInt64) throws(FUSEFailure) -> [UInt8] {
        let node = try node(id)
        guard node.kind == .link else { throw .invalid }
        let parent = try locate(node).parent
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = Self.withName(node.name) { name in
            buffer.withUnsafeMutableBytes { readlinkat(parent, name, $0.baseAddress, $0.count) }
        }
        guard count >= 0 else { throw .system }
        return Array(buffer.prefix(count))
    }

    private func statfs(_ id: UInt64) throws(FUSEFailure) -> [UInt8] {
        let descriptor: Int32?
        if id == FUSE.rootID {
            descriptor = shares.values.min { $0.folder.name < $1.folder.name }?.descriptor
        } else {
            descriptor = try share(of: try node(id)).descriptor
        }
        var volume = Darwin.statfs()
        var writer = FUSEWriter()
        if let descriptor {
            guard fstatfs(descriptor, &volume) == 0 else { throw .system }
            writer.u64(volume.f_blocks)
            writer.u64(volume.f_bfree)
            writer.u64(volume.f_bavail)
            writer.u64(volume.f_files)
            writer.u64(volume.f_ffree)
            writer.u32(volume.f_bsize)
        } else {
            writer.zeros(40)
            writer.u32(4096)
        }
        writer.u32(UInt32(NAME_MAX))
        writer.u32(descriptor == nil ? 4096 : volume.f_bsize)
        writer.zeros(28)
        return writer.bytes
    }

    // MARK: - Changes

    private func mkdir(parent: UInt64, _ body: inout FUSEReader) throws(FUSEFailure) -> [UInt8] {
        let mode = try body.u32()
        let mask = try body.u32()
        let name = try body.name()
        try writableDirectory(parent)
        let descriptor = try directory(parent)
        try makeRoomForNode()
        guard Self.withName(name, { mkdirat(descriptor, $0, mode_t(mode & ~mask & 0o777)) }) == 0 else {
            throw .system
        }
        var status = stat()
        guard Self.withName(name, { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw .system
        }
        let (id, node) = try entry(parent: parent, name: name, status: status)
        return entryReply(id, attributes(of: node, status))
    }

    private func unlink(parent: UInt64, name: [UInt8], directory isDirectory: Bool) throws(FUSEFailure) -> [UInt8] {
        try writableDirectory(parent)
        let descriptor = try directory(parent)
        guard Self.withName(name, { unlinkat(descriptor, $0, isDirectory ? AT_REMOVEDIR : 0) }) == 0 else {
            throw .system
        }
        unname(NodeKey(parent: parent, name: name))
        return []
    }

    // RENAME_NOREPLACE and RENAME_EXCHANGE are renameatx_np's RENAME_EXCL and RENAME_SWAP. Another flag is EINVAL,
    // on which virtiofs.exe tries RENAME. A node stays in its share for its whole life, so a rename between two is
    // EXDEV.
    private func rename(from source: UInt64, _ name: [UInt8], to target: UInt64, _ newName: [UInt8], flags: UInt32)
        throws(FUSEFailure) -> [UInt8]
    {
        let darwinFlags: UInt32
        switch flags {
        case 0: darwinFlags = 0
        case FUSE.renameNoReplace: darwinFlags = UInt32(RENAME_EXCL)
        case FUSE.renameExchange: darwinFlags = UInt32(RENAME_SWAP)
        default: throw .invalid
        }
        try writableDirectory(source)
        try writableDirectory(target)
        guard try node(source).share == (try node(target).share) else { throw .crossDevice }
        let from = try directory(source)
        let to = try directory(target)
        let result = Self.withName(name) { old in
            Self.withName(newName) { new in renameatx_np(from, old, to, new, darwinFlags) }
        }
        guard result == 0 else { throw .system }
        let oldKey = NodeKey(parent: source, name: name)
        let newKey = NodeKey(parent: target, name: newName)
        let moved = names.removeValue(forKey: oldKey)
        let replaced = names.removeValue(forKey: newKey)
        if let moved {
            names[newKey] = moved
            nodes[moved]?.parent = target
            nodes[moved]?.name = newName
        }
        if flags == FUSE.renameExchange, let replaced {
            names[oldKey] = replaced
            nodes[replaced]?.parent = source
            nodes[replaced]?.name = name
        } else if let replaced {
            orphans.insert(replaced)
        }
        return []
    }

    // MARK: - Files

    // Opens a regular file node with `flags`, without following a link or blocking on a pipe, and checks that it is
    // still the node.
    private func openFile(_ node: Node, flags: Int32) throws(FUSEFailure) -> Int32 {
        switch node.kind {
        case .directory: throw .isDirectory
        case .link: throw .loop
        case .other: throw .accessDenied
        case .file: break
        }
        let parent = try locate(node).parent
        let descriptor = Self.withName(node.name) {
            openat(parent, $0, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw .system }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, node.matches(status) else {
            close(descriptor)
            throw .noEntry
        }
        return descriptor
    }

    private func newHandle(_ handle: Handle) throws(FUSEFailure) -> UInt64 {
        guard handles.count < limits.handles else {
            var handle = handle
            handle.close()
            throw .tooManyFiles
        }
        let id = nextHandle
        nextHandle += 1
        handles[id] = handle
        return id
    }

    private func openReply(_ handle: UInt64) -> [UInt8] {
        var writer = FUSEWriter()
        writer.u64(handle)
        writer.u32(0)
        writer.u32(0)
        return writer.bytes
    }

    private func open(_ id: UInt64, flags: UInt32) throws(FUSEFailure) -> [UInt8] {
        guard id != FUSE.rootID else { throw .isDirectory }
        let node = try node(id)
        let writes = LinuxOpenFlags.writes(flags)
        if writes { try writable(node) }
        guard handles.count < limits.handles else { throw .tooManyFiles }
        let open = LinuxOpenFlags.darwin(flags & ~(LinuxOpenFlags.create | LinuxOpenFlags.exclusive))
        let descriptor = try openFile(node, flags: open)
        let handle = try newHandle(
            Handle(node: id, share: node.share, descriptor: descriptor, kind: .file(writable: writes)))
        return openReply(handle)
    }

    // virtiofs.exe sends only the access mode and O_EXCL, so O_CREAT is added.
    private func create(parent: UInt64, _ body: inout FUSEReader) throws(FUSEFailure) -> [UInt8] {
        let flags = try body.u32()
        let mode = try body.u32()
        let mask = try body.u32()
        try body.skip(4)
        let name = try body.name()
        try writableDirectory(parent)
        let directory = try directory(parent)
        guard handles.count < limits.handles else { throw .tooManyFiles }
        try makeRoomForNode()
        var existing = stat()
        if Self.withName(name, { fstatat(directory, $0, &existing, AT_SYMLINK_NOFOLLOW) }) == 0 {
            guard flags & LinuxOpenFlags.exclusive == 0 else { throw .exists }
            guard existing.st_mode & S_IFMT == S_IFREG else {
                throw existing.st_mode & S_IFMT == S_IFDIR ? .isDirectory : .accessDenied
            }
        }
        let open = LinuxOpenFlags.darwin(flags) | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let descriptor = Self.withName(name) { openat(directory, $0, open, mode_t(mode & ~mask & 0o777)) }
        guard descriptor >= 0 else { throw .system }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw .accessDenied
        }
        let id: UInt64
        let node: Node
        do {
            (id, node) = try entry(parent: parent, name: name, status: status)
        } catch {
            close(descriptor)
            throw error
        }
        let writes = flags & LinuxOpenFlags.accessMode != UInt32(O_RDONLY)
        let handle = try newHandle(
            Handle(node: id, share: node.share, descriptor: descriptor, kind: .file(writable: writes)))
        var writer = FUSEWriter()
        writeEntry(id, attributes(of: node, status), into: &writer)
        writer.append(openReply(handle))
        return writer.bytes
    }

    private func openHandle(_ id: UInt64) throws(FUSEFailure) -> Handle {
        guard let handle = handles[id] else { throw .badHandle }
        guard handle.descriptor >= 0 || handle.kind == .root else { throw .noEntry }
        return handle
    }

    private func read(_ body: inout FUSEReader, into room: UnsafeMutableRawBufferPointer) throws(FUSEFailure) -> Int {
        let handle = try openHandle(body.u64())
        let offset = try body.u64()
        let size = Int(try body.u32())
        guard case .file = handle.kind else { throw .isDirectory }
        guard offset <= UInt64(Int64.max) else { throw .invalid }
        let wanted = min(size, room.count, Self.maximumWrite)
        var done = 0
        while done < wanted {
            let count = pread(
                handle.descriptor, room.baseAddress.map { $0 + done }, wanted - done, off_t(offset) + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .system }
            if count == 0 { break }
            done += count
        }
        return done
    }

    private func write(_ body: inout FUSEReader) throws(FUSEFailure) -> [UInt8] {
        let handle = try openHandle(body.u64())
        let offset = try body.u64()
        let size = Int(try body.u32())
        try body.skip(20)
        let data = try body.data(size)
        guard case .file(let writes) = handle.kind, writes else { throw .badHandle }
        guard let share = shares[handle.share] else { throw .noEntry }
        guard !share.folder.readOnly else { throw .accessDenied }
        guard offset <= UInt64(Int64.max) else { throw .invalid }
        var done = 0
        while done < data.count {
            let count = pwrite(
                handle.descriptor, data.baseAddress.map { $0 + done }, data.count - done, off_t(offset) + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw .system }
            done += count
        }
        var writer = FUSEWriter()
        writer.u32(UInt32(done))
        writer.u32(0)
        return writer.bytes
    }

    private func release(_ id: UInt64) throws(FUSEFailure) {
        guard var handle = handles.removeValue(forKey: id) else { throw .badHandle }
        handle.close()
    }

    // F_FULLFSYNC, so that the data reaches the disk and not only its cache.
    private func sync(_ id: UInt64) throws(FUSEFailure) {
        let handle = try openHandle(id)
        guard handle.kind != .root else { return }
        if fcntl(handle.descriptor, F_FULLFSYNC) == 0 { return }
        guard fsync(handle.descriptor) == 0 else { throw .system }
    }

    private func fallocate(_ body: inout FUSEReader) throws(FUSEFailure) -> [UInt8] {
        let handle = try openHandle(body.u64())
        let offset = try body.u64()
        let length = try body.u64()
        let mode = try body.u32()
        guard case .file(let writes) = handle.kind, writes else { throw .badHandle }
        guard let share = shares[handle.share] else { throw .noEntry }
        guard !share.folder.readOnly else { throw .accessDenied }
        guard offset <= UInt64(Int64.max), length <= UInt64(Int64.max) - offset else { throw .invalid }
        let end = off_t(offset + length)
        var status = stat()
        guard fstat(handle.descriptor, &status) == 0 else { throw .system }
        switch mode {
        case 0, FUSE.keepSize:
            // F_PEOFPOSMODE counts from the end of what the file has allocated. An allocation is advice the volume
            // may not take.
            let missing = end - off_t(status.st_blocks) * 512
            if missing > 0 {
                var store = fstore_t(
                    fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: missing,
                    fst_bytesalloc: 0)
                _ = fcntl(handle.descriptor, F_PREALLOCATE, &store)
            }
            if mode == 0, end > status.st_size {
                guard ftruncate(handle.descriptor, end) == 0 else { throw .system }
            }
        case FUSE.punchHole | FUSE.keepSize:
            try punchHole(handle.descriptor, from: off_t(offset), to: min(end, status.st_size))
        default:
            throw .notSupported
        }
        return []
    }

    // F_PUNCHHOLE takes whole blocks of the volume; the parts of blocks at either end are written with zeros, as
    // Linux does.
    private func punchHole(_ descriptor: Int32, from start: off_t, to end: off_t) throws(FUSEFailure) {
        guard start < end else { return }
        var volume = Darwin.statfs()
        guard fstatfs(descriptor, &volume) == 0 else { throw .system }
        let block = off_t(max(volume.f_bsize, 1))
        let first = (start + block - 1) / block * block
        let last = end / block * block
        guard first < last else { return try zero(descriptor, from: start, to: end) }
        var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: first, fp_length: last - first)
        guard fcntl(descriptor, F_PUNCHHOLE, &hole) == 0 else { throw .system }
        try zero(descriptor, from: start, to: first)
        try zero(descriptor, from: last, to: end)
    }

    private func zero(_ descriptor: Int32, from start: off_t, to end: off_t) throws(FUSEFailure) {
        guard start < end else { return }
        let zeros = [UInt8](repeating: 0, count: Int(end - start))
        var done = 0
        while done < zeros.count {
            let count = zeros.withUnsafeBytes {
                pwrite(descriptor, $0.baseAddress.map { $0 + done }, zeros.count - done, start + off_t(done))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw .system }
            done += count
        }
    }

    // MARK: - Directories

    // A directory's handle reads the host's listing as the guest asks for it, so a listing never holds more than one
    // entry.
    private func opendir(_ id: UInt64) throws(FUSEFailure) -> [UInt8] {
        guard handles.count < limits.handles else { throw .tooManyFiles }
        if id == FUSE.rootID {
            return openReply(try newHandle(Handle(node: id, share: 0, descriptor: -1, kind: .root)))
        }
        let node = try node(id)
        guard node.kind == .directory else { throw .notDirectory }
        let descriptor = openat(try directory(id), ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw .system }
        guard let stream = fdopendir(descriptor) else {
            let failure = FUSEFailure.system
            close(descriptor)
            throw failure
        }
        var handle = Handle(node: id, share: node.share, descriptor: descriptor, kind: .directory)
        handle.stream = stream
        return openReply(try newHandle(handle))
    }

    // Entries from `offset` on, each with the index of the next as its offset, as many as `size` and the room hold.
    // Offset 0 reads the host's listing again. With READDIRPLUS each entry but . and .. is looked up.
    private func readdir(_ body: inout FUSEReader, plus: Bool, into room: UnsafeMutableRawBufferPointer)
        throws(FUSEFailure) -> Int
    {
        let id = try body.u64()
        let offset = try body.u64()
        let size = Int(try body.u32())
        var handle = try openHandle(id)
        if case .file = handle.kind { throw .notDirectory }
        defer { handles[id] = handle }
        if offset == 0 { handle.rewind() }
        let limit = min(size, room.count)
        var writer = FUSEWriter()
        var index = Int(clamping: offset)
        while let entry = try listed(index, of: &handle) {
            let length = (plus ? FUSE.entrySize : 0) + FUSE.direntHeaderSize + entry.name.count
            guard writer.bytes.count + (length + 7) & ~7 <= limit else { break }
            var inode = entry.inode
            var type = entry.type
            if plus {
                guard let (node, attributes) = lookedUp(entry, in: handle) else {
                    handle.advance(from: index)
                    index += 1
                    continue
                }
                inode = attributes.inode
                type = attributes.directoryType
                writeEntry(node, attributes, into: &writer)
            }
            writer.u64(inode)
            writer.u64(UInt64(index + 1))
            writer.u32(UInt32(entry.name.count))
            writer.u32(type)
            writer.append(entry.name)
            writer.align()
            handle.advance(from: index)
            index += 1
        }
        room.copyBytes(from: writer.bytes)
        return writer.bytes.count
    }

    // The entry at `index` of a handle's listing: the shares at the root; ., .. and then the host's in a directory,
    // read on from where its stream is, or from its start again when the guest asks for another place.
    private func listed(_ index: Int, of handle: inout Handle) throws(FUSEFailure) -> ListedEntry? {
        if handle.kind == .root {
            let shares = shares.values.sorted { $0.folder.name < $1.folder.name }
            guard index < shares.count, let node = nodes[shares[index].node] else { return nil }
            return ListedEntry(name: node.name, inode: inode(of: node), type: UInt32(DT_DIR), isDot: false)
        }
        let node = try node(handle.node)
        switch index {
        case 0:
            return ListedEntry(name: [0x2E], inode: inode(of: node), type: UInt32(DT_DIR), isDot: true)
        case 1:
            let parent = node.isShareRoot ? FUSE.rootID : (nodes[node.parent].map(inode(of:)) ?? inode(of: node))
            return ListedEntry(name: [0x2E, 0x2E], inode: parent, type: UInt32(DT_DIR), isDot: true)
        default:
            let slot = shares[node.share]?.slot ?? 0
            if handle.next != index { handle.rewind() }
            while handle.next < index {
                guard handle.peek(slot: slot) != nil else { return nil }
                handle.advance(from: handle.next)
            }
            return handle.peek(slot: slot)
        }
    }

    // An entry of READDIRPLUS with its node and attributes, nil for an entry gone since it was listed. The node is 0,
    // which a driver keeps nothing for, for . and .. and for an entry the guest has no node of yet, but for a link:
    // virtiofs.exe reads a link's target by its node to show the link.
    private func lookedUp(_ entry: ListedEntry, in handle: Handle) -> (UInt64, FUSEAttributes)? {
        if handle.kind == .root {
            guard let id = names[NodeKey(parent: FUSE.rootID, name: entry.name)], var node = nodes[id],
                let share = shares[node.share]
            else { return nil }
            var status = stat()
            guard fstat(share.descriptor, &status) == 0 else { return nil }
            node.lookups += 1
            nodes[id] = node
            return (id, attributes(of: node, status))
        }
        var status = stat()
        if entry.isDot {
            guard fstat(handle.descriptor, &status) == 0 else { return nil }
            return (0, attributes(status, inode: entry.inode, share: handle.share))
        }
        guard Self.withName(entry.name, { fstatat(handle.descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            return nil
        }
        if let id = names[NodeKey(parent: handle.node, name: entry.name)], var node = nodes[id], node.matches(status) {
            node.lookups += 1
            nodes[id] = node
            return (id, attributes(of: node, status))
        }
        if Node.Kind(status.st_mode) == .link,
            let (id, node) = try? self.entry(parent: handle.node, name: entry.name, status: status)
        {
            return (id, attributes(of: node, status))
        }
        return (0, attributes(status, inode: inode(UInt64(status.st_ino), in: handle.share), share: handle.share))
    }

    // MARK: - Names

    // A folder's path on its volume, through the nearest folder of it that exists. Two paths compare only in this
    // form: /Users is /System/Volumes/Data/Users, which a firmlink would hide.
    static func volumePath(_ url: URL) -> URL {
        var names = url.path(percentEncoded: false).split(separator: "/").map(String.init)
        var rest: [String] = []
        while true {
            let descriptor = Darwin.open("/" + names.joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if descriptor >= 0 {
                defer { close(descriptor) }
                return path(of: descriptor).map { rest.reduce($0) { $0.appending(path: $1) } } ?? url
            }
            guard let last = names.popLast() else { return url }
            rest.insert(last, at: 0)
        }
    }

    // Where an open file is now on its volume, through no link or firmlink.
    static func path(of descriptor: Int32) -> URL? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH_NOFIRMLINK, &buffer) == 0 else { return nil }
        return URL(filePath: String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self))
    }

    static func withName<Result>(_ name: [UInt8], _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        body(name.map { CChar(bitPattern: $0) } + [0])
    }
}

public struct ShareCheckFailure: Error, CustomStringConvertible, Sendable {
    public var description: String
}

enum ShareProblem: Error, CustomStringConvertible {
    case cannotOpen(String, String)
    case protected(String)
    case overlapping(String)

    var description: String {
        switch self {
        case .cannotOpen(let path, let reason): "the worker cannot open \(path): \(reason)"
        case .protected(let path): "\(path) holds or is inside OSMates' machine library or image cache"
        case .overlapping(let path): "\(path) is inside another share's folder, or holds it"
        }
    }
}

struct Share {
    var folder: SharedFolder
    var slot: UInt64
    let descriptor: Int32
    // The node of the share's folder, a child of the root.
    var node: UInt64
}

struct NodeKey: Hashable {
    var parent: UInt64
    var name: [UInt8]
}

struct Node {
    enum Kind: UInt8, Codable {
        case directory, file, link, other

        init(_ mode: mode_t) {
            switch mode & S_IFMT {
            case S_IFDIR: self = .directory
            case S_IFREG: self = .file
            case S_IFLNK: self = .link
            default: self = .other
            }
        }
    }

    let share: UInt64
    var parent: UInt64
    var name: [UInt8]
    let device: UInt64
    let inode: UInt64
    let kind: Kind
    var lookups: UInt64
    let isShareRoot: Bool

    func matches(_ status: stat) -> Bool {
        UInt64(UInt32(bitPattern: status.st_dev)) == device && status.st_ino == inode && Kind(status.st_mode) == kind
    }
}

struct Handle {
    enum Kind: Equatable {
        case file(writable: Bool)
        case directory
        case root
    }

    let node: UInt64
    let share: UInt64
    // -1 once its share is gone, and for the root. A directory's belongs to `stream`.
    var descriptor: Int32
    let kind: Kind
    // A directory's listing as the host gives it: `next` is the index of the entry it gives next, after . and ..,
    // which `current` holds once read.
    var stream: UnsafeMutablePointer<DIR>?
    private(set) var next = 2
    private var current: ListedEntry?

    init(node: UInt64, share: UInt64, descriptor: Int32, kind: Kind) {
        self.node = node
        self.share = share
        self.descriptor = descriptor
        self.kind = kind
    }

    var isWritable: Bool { kind == .file(writable: true) }

    mutating func rewind() {
        guard let stream else { return }
        rewinddir(stream)
        next = 2
        current = nil
    }

    // The entry at `next`, with the inode the guest sees for the share in `slot`.
    mutating func peek(slot: UInt64) -> ListedEntry? {
        if let current { return current }
        guard let stream else { return nil }
        while let item = Darwin.readdir(stream) {
            let name = withUnsafeBytes(of: item.pointee.d_name) { Array($0.prefix(Int(item.pointee.d_namlen))) }
            guard !FUSE.isDots(name) else { continue }
            current = ListedEntry(
                name: name, inode: slot << 56 | item.pointee.d_ino & 0x00FF_FFFF_FFFF_FFFF,
                type: UInt32(item.pointee.d_type), isDot: false)
            return current
        }
        return nil
    }

    // Past the entry at `index`, once the guest has it.
    mutating func advance(from index: Int) {
        guard stream != nil, index == next else { return }
        next += 1
        current = nil
    }

    mutating func close() {
        if let stream {
            closedir(stream)
        } else if descriptor >= 0 {
            Darwin.close(descriptor)
        }
        stream = nil
        descriptor = -1
        current = nil
    }
}

struct ListedEntry {
    var name: [UInt8]
    var inode: UInt64
    var type: UInt32
    var isDot: Bool
}

// Directory descriptors by node, the least recently used closed first, but never one the request in progress used.
struct DescriptorCache {
    private var entries: [UInt64: (descriptor: Int32, used: UInt64)] = [:]
    private var clock: UInt64 = 0
    private var requestStart: UInt64 = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func beginRequest() {
        clock += 1
        requestStart = clock
    }

    mutating func descriptor(of node: UInt64) -> Int32? {
        guard let entry = entries[node] else { return nil }
        clock += 1
        entries[node]?.used = clock
        return entry.descriptor
    }

    mutating func insert(_ descriptor: Int32, for node: UInt64) {
        clock += 1
        entries[node] = (descriptor, clock)
        while entries.count > capacity,
            let oldest = entries.filter({ $0.value.used < requestStart }).min(by: { $0.value.used < $1.value.used })
        {
            remove(oldest.key)
        }
    }

    mutating func remove(_ node: UInt64) {
        guard let entry = entries.removeValue(forKey: node) else { return }
        close(entry.descriptor)
    }

    mutating func removeAll() {
        for entry in entries.values {
            close(entry.descriptor)
        }
        entries = [:]
    }
}

// MARK: - Saved sessions (ADR-0064)

// The guest's nodes and open files, for a machine saved with its memory: its driver holds their numbers. The shares
// are found again by name and folder; a node of a share gone since, or whose file another took the place of, answers
// ENOENT as an evicted node does, and so does a file that cannot be opened again.
extension FUSEServer {
    struct SavedSession: Codable, Equatable {
        struct SavedShare: Codable, Equatable {
            var name: String
            var folder: String
            var slot: UInt64
        }

        struct SavedNode: Codable, Equatable {
            var id: UInt64
            var share: String
            var parent: UInt64
            var name: Data
            var device: UInt64
            var inode: UInt64
            var kind: Node.Kind
            var lookups: UInt64
            var isShareRoot: Bool
            var isOrphan: Bool
        }

        struct SavedHandle: Codable, Equatable {
            enum Kind: UInt8, Codable {
                case reading, writing, directory, root
            }

            var id: UInt64
            var node: UInt64
            var kind: Kind
        }

        struct SavedTime: Codable, Equatable {
            var seconds: Int
            var nanoseconds: Int
        }

        var isInitialized: Bool
        var started: SavedTime
        var nextNode: UInt64
        var nextHandle: UInt64
        var shares: [SavedShare]
        var nodes: [SavedNode]
        var handles: [SavedHandle]
    }

    public struct SessionError: Error, CustomStringConvertible {
        public var description: String
    }

    public func saveSession() throws -> Data {
        let session = lock.withLock { () -> SavedSession in
            let names = Dictionary(uniqueKeysWithValues: shares.map { ($0.key, $0.value.folder.name) })
            return SavedSession(
                isInitialized: isInitialized,
                started: SavedSession.SavedTime(seconds: started.tv_sec, nanoseconds: started.tv_nsec),
                nextNode: nextNode,
                nextHandle: nextHandle,
                shares: shares.values.map {
                    SavedSession.SavedShare(
                        name: $0.folder.name, folder: $0.folder.folder.path(percentEncoded: false), slot: $0.slot)
                },
                nodes: nodes.compactMap { id, node in
                    names[node.share].map { share in
                        SavedSession.SavedNode(
                            id: id, share: share, parent: node.parent, name: Data(node.name), device: node.device,
                            inode: node.inode, kind: node.kind, lookups: node.lookups,
                            isShareRoot: node.isShareRoot, isOrphan: orphans.contains(id))
                    }
                },
                handles: handles.map { id, handle in
                    let kind: SavedSession.SavedHandle.Kind =
                        switch handle.kind {
                        case .file(let writable): writable ? .writing : .reading
                        case .directory: .directory
                        case .root: .root
                        }
                    return SavedSession.SavedHandle(id: id, node: handle.node, kind: kind)
                })
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(session)
    }

    // Into a server with the machine's shares whose guest has not started.
    public func restoreSession(_ data: Data) throws {
        let session: SavedSession
        do {
            session = try PropertyListDecoder().decode(SavedSession.self, from: data)
        } catch {
            throw SessionError(description: "the shares' session cannot be read: \(error)")
        }
        try lock.withLock {
            guard !isInitialized, handles.isEmpty else {
                throw SessionError(description: "the shares' session can only go into a server that has none")
            }
            try restoreLocked(session)
        }
    }

    private func restoreLocked(_ session: SavedSession) throws {
        func failure(_ reason: String) -> SessionError { SessionError(description: "the shares' session \(reason)") }
        let ids = Set(session.nodes.map(\.id))
        guard ids.count == session.nodes.count, session.nodes.count <= limits.nodes,
            session.handles.count <= limits.handles, Set(session.handles.map(\.id)).count == session.handles.count,
            !ids.contains(FUSE.rootID), !ids.contains(0),
            session.nodes.allSatisfy({ $0.isShareRoot ? $0.parent == FUSE.rootID : ids.contains($0.parent) })
        else { throw failure("has nodes or files this server cannot have") }
        var found: [String: UInt64] = [:]
        for saved in session.shares {
            if let (id, _) = shares.first(where: {
                $0.value.folder.name == saved.name && $0.value.folder.folder.path(percentEncoded: false) == saved.folder
            }) {
                found[saved.name] = id
                if !shares.contains(where: { $0.key != id && $0.value.slot == saved.slot }),
                    (1...UInt64(UInt8.max)).contains(saved.slot)
                {
                    shares[id]?.slot = saved.slot
                }
            }
        }
        let current = nodes
        nodes = [:]
        names = [:]
        orphans = []
        directories.removeAll()
        for saved in session.nodes {
            guard let share = found[saved.share] else { continue }
            nodes[saved.id] = Node(
                share: share, parent: saved.parent, name: [UInt8](saved.name), device: saved.device,
                inode: saved.inode, kind: saved.kind, lookups: saved.lookups,
                isShareRoot: saved.isShareRoot)
            if saved.isShareRoot {
                shares[share]?.node = saved.id
            }
            if saved.isOrphan {
                orphans.insert(saved.id)
            } else {
                names[NodeKey(parent: saved.parent, name: [UInt8](saved.name))] = saved.id
            }
        }
        nextNode = max(nextNode, session.nextNode, (ids.max() ?? 0) + 1)
        // A share added since the save keeps the root it has, under a number the session did not use.
        for (id, share) in shares where nodes[share.node]?.share != id {
            guard var root = current[share.node] else { continue }
            root.lookups = 0
            let number = nextNode
            nextNode += 1
            nodes[number] = root
            names[NodeKey(parent: FUSE.rootID, name: root.name)] = number
            shares[id]?.node = number
        }
        for saved in session.handles {
            handles[saved.id] = reopened(saved)
        }
        nextHandle = max(nextHandle, session.nextHandle, (session.handles.map(\.id).max() ?? 0) + 1)
        started = timespec(tv_sec: session.started.seconds, tv_nsec: session.started.nanoseconds)
        isInitialized = session.isInitialized
    }

    // A handle without a descriptor answers ENOENT.
    private func reopened(_ saved: SavedSession.SavedHandle) -> Handle {
        let gone = { (kind: Handle.Kind) in Handle(node: saved.node, share: 0, descriptor: -1, kind: kind) }
        if saved.kind == .root {
            return Handle(node: FUSE.rootID, share: 0, descriptor: -1, kind: .root)
        }
        guard let node = nodes[saved.node], shares[node.share] != nil else {
            return gone(saved.kind == .directory ? .directory : .file(writable: saved.kind == .writing))
        }
        switch saved.kind {
        case .reading, .writing:
            let writes = saved.kind == .writing
            let flags = writes ? O_RDWR : O_RDONLY
            guard !writes || (try? writable(node)) != nil,
                let descriptor = (try? openFile(node, flags: flags))
                    ?? (writes ? try? openFile(node, flags: O_WRONLY) : nil)
            else { return gone(.file(writable: writes)) }
            return Handle(node: saved.node, share: node.share, descriptor: descriptor, kind: .file(writable: writes))
        case .directory, .root:
            guard node.kind == .directory, let parent = try? directory(saved.node) else { return gone(.directory) }
            let descriptor = openat(parent, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { return gone(.directory) }
            guard let stream = fdopendir(descriptor) else {
                close(descriptor)
                return gone(.directory)
            }
            var handle = Handle(node: saved.node, share: node.share, descriptor: descriptor, kind: .directory)
            handle.stream = stream
            return handle
        }
    }
}
