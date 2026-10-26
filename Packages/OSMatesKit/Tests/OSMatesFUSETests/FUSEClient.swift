import Darwin
import Foundation
import OSMatesDomain

@testable import OSMatesFUSE

// Speaks FUSE 7.31 to a server as a driver does, with Linux's numbers, and reads its replies.
final class FUSEClient {
    struct Reply {
        var error: Int32
        var payload: [UInt8]

        func u64(at offset: Int) -> UInt64 {
            payload[offset..<offset + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        func u32(at offset: Int) -> UInt32 {
            payload[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }

        func u16(at offset: Int) -> UInt16 {
            payload[offset..<offset + 2].reversed().reduce(0) { $0 << 8 | UInt16($1) }
        }

        // fuse_entry_out: the node and its attributes.
        var node: UInt64 { u64(at: 0) }
        var entryAttributes: Attributes { Attributes(bytes: Array(payload[40..<128])) }
        // fuse_attr_out.
        var attributes: Attributes { Attributes(bytes: Array(payload[16..<104])) }
    }

    struct Attributes {
        var bytes: [UInt8]

        private func u64(_ offset: Int) -> UInt64 {
            bytes[offset..<offset + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        private func u32(_ offset: Int) -> UInt32 {
            bytes[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }

        var inode: UInt64 { u64(0) }
        var size: UInt64 { u64(8) }
        var modificationTime: UInt64 { u64(32) }
        var mode: UInt32 { u32(60) }
        var uid: UInt32 { u32(68) }
        var isDirectory: Bool { mode & 0o170000 == 0o040000 }
        var isLink: Bool { mode & 0o170000 == 0o120000 }
    }

    // A dirent of READDIR or READDIRPLUS.
    struct Entry {
        var name: String
        var node: UInt64
        var inode: UInt64
        var offset: UInt64
        var type: UInt32
        // READDIRPLUS's.
        var attributes: Attributes?
    }

    let server: FUSEServer
    private var unique: UInt64 = 0

    init(_ server: FUSEServer) {
        self.server = server
    }

    static func u32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
    static func u64(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
    static func name(_ text: String) -> [UInt8] { Array(text.utf8) + [0] }

    // The request's bytes as a driver writes them, and the reply's.
    func send(_ opcode: UInt32, node: UInt64, _ body: [UInt8], room: Int = FUSEServer.maximumReply) -> Reply? {
        unique += 1
        let header =
            Self.u32(UInt32(40 + body.count)) + Self.u32(opcode) + Self.u64(unique) + Self.u64(node)
            + [UInt8](repeating: 0, count: 16)
        return exchange(header + body, room: room)
    }

    func exchange(_ request: [UInt8], room: Int = FUSEServer.maximumReply) -> Reply? {
        let reply = UnsafeMutableRawBufferPointer.allocate(byteCount: room, alignment: 8)
        defer { reply.deallocate() }
        let length = request.withUnsafeBytes { server.handle($0, reply: reply) }
        guard length >= 16 else { return nil }
        let bytes = [UInt8](reply.prefix(length))
        let error = Int32(bitPattern: bytes[4..<8].reversed().reduce(0) { $0 << 8 | UInt32($1) })
        return Reply(error: -error, payload: Array(bytes[16...]))
    }

    @discardableResult
    func initialize(minor: UInt32 = 31, flags: UInt32 = 1 << 13 | 1 << 22) -> Reply? {
        send(26, node: 1, Self.u32(7) + Self.u32(minor) + Self.u32(0) + Self.u32(flags))
    }

    func lookup(_ parent: UInt64, _ name: String) -> Reply? {
        send(1, node: parent, Self.name(name))
    }

    // The node at a path of names from the root, looked up name by name.
    func node(_ path: String) -> UInt64? {
        var node = FUSE.rootID
        for name in path.split(separator: "/") {
            guard let reply = lookup(node, String(name)), reply.error == 0 else { return nil }
            node = reply.node
        }
        return node
    }

    func getattr(_ node: UInt64, handle: UInt64? = nil) -> Reply? {
        send(3, node: node, Self.u32(handle == nil ? 0 : 1) + Self.u32(0) + Self.u64(handle ?? 0))
    }

    // Linux's flags.
    func open(_ node: UInt64, flags: UInt32) -> Reply? {
        send(14, node: node, Self.u32(flags) + Self.u32(0))
    }

    func create(_ parent: UInt64, _ name: String, flags: UInt32, mode: UInt32 = 0o644) -> Reply? {
        send(35, node: parent, Self.u32(flags) + Self.u32(mode) + Self.u32(0) + Self.u32(0) + Self.name(name))
    }

    func read(_ handle: UInt64, offset: UInt64 = 0, size: UInt32) -> Reply? {
        send(
            15, node: 0,
            Self.u64(handle) + Self.u64(offset) + Self.u32(size) + Self.u32(0) + Self.u64(0) + Self.u32(0) + Self.u32(0)
        )
    }

    func write(_ handle: UInt64, offset: UInt64 = 0, _ data: [UInt8]) -> Reply? {
        send(
            16, node: 0,
            Self.u64(handle) + Self.u64(offset) + Self.u32(UInt32(data.count)) + Self.u32(0) + Self.u64(0)
                + Self.u32(0) + Self.u32(0) + data)
    }

    func release(_ handle: UInt64, directory: Bool = false) -> Reply? {
        send(directory ? 29 : 18, node: 0, Self.u64(handle) + Self.u32(0) + Self.u32(0) + Self.u64(0))
    }

    func mkdir(_ parent: UInt64, _ name: String, mode: UInt32 = 0o755) -> Reply? {
        send(9, node: parent, Self.u32(mode) + Self.u32(0) + Self.name(name))
    }

    func unlink(_ parent: UInt64, _ name: String) -> Reply? {
        send(10, node: parent, Self.name(name))
    }

    func rmdir(_ parent: UInt64, _ name: String) -> Reply? {
        send(11, node: parent, Self.name(name))
    }

    func rename(_ parent: UInt64, _ name: String, to target: UInt64, _ newName: String) -> Reply? {
        send(12, node: parent, Self.u64(target) + Self.name(name) + Self.name(newName))
    }

    func rename2(_ parent: UInt64, _ name: String, to target: UInt64, _ newName: String, flags: UInt32) -> Reply? {
        send(45, node: parent, Self.u64(target) + Self.u32(flags) + Self.u32(0) + Self.name(name) + Self.name(newName))
    }

    // fuse_setattr_in with what `valid` names.
    func setattr(
        _ node: UInt64, valid: UInt32, handle: UInt64 = 0, size: UInt64 = 0, mtime: UInt64 = 0,
        mtimeNanoseconds: UInt32 = 0, mode: UInt32 = 0, uid: UInt32 = 0, gid: UInt32 = 0
    ) -> Reply? {
        send(
            4, node: node,
            Self.u32(valid) + Self.u32(0) + Self.u64(handle) + Self.u64(size) + Self.u64(0) + Self.u64(0)
                + Self.u64(mtime) + Self.u64(0) + Self.u32(0) + Self.u32(mtimeNanoseconds) + Self.u32(0)
                + Self.u32(mode)
                + Self.u32(0) + Self.u32(uid) + Self.u32(gid) + Self.u32(0))
    }

    func opendir(_ node: UInt64) -> Reply? {
        send(27, node: node, Self.u32(0) + Self.u32(0))
    }

    func readdir(_ handle: UInt64, offset: UInt64 = 0, size: UInt32 = 65536, plus: Bool) -> Reply? {
        send(
            plus ? 44 : 28, node: 0,
            Self.u64(handle) + Self.u64(offset) + Self.u32(size) + Self.u32(0) + Self.u64(0) + Self.u32(0)
                + Self.u32(0))
    }

    // The whole listing of a directory, through its handle, with READDIRPLUS or READDIR.
    func list(_ node: UInt64, plus: Bool = true) -> [Entry]? {
        guard let opened = opendir(node), opened.error == 0 else { return nil }
        let handle = opened.u64(at: 0)
        defer { _ = release(handle, directory: true) }
        var entries: [Entry] = []
        var offset: UInt64 = 0
        while let reply = readdir(handle, offset: offset, plus: plus), reply.error == 0, !reply.payload.isEmpty {
            entries += Self.entries(of: reply.payload, plus: plus)
            offset = entries.last?.offset ?? offset
        }
        return entries
    }

    static func entries(of payload: [UInt8], plus: Bool) -> [Entry] {
        let reply = Reply(error: 0, payload: payload)
        var entries: [Entry] = []
        var position = 0
        while position < payload.count {
            let node = plus ? reply.u64(at: position) : 0
            let dirent = position + (plus ? 128 : 0)
            let length = Int(reply.u32(at: dirent + 16))
            let name = String(decoding: payload[dirent + 24..<dirent + 24 + length], as: UTF8.self)
            entries.append(
                Entry(
                    name: name, node: node, inode: reply.u64(at: dirent), offset: reply.u64(at: dirent + 8),
                    type: reply.u32(at: dirent + 20),
                    attributes: plus ? Attributes(bytes: Array(payload[position + 40..<dirent])) : nil))
            position = (dirent + 24 + length + 7) & ~7
        }
        return entries
    }

    func forget(_ node: UInt64, _ count: UInt64) {
        _ = send(2, node: node, Self.u64(count))
    }

    func batchForget(_ nodes: [(UInt64, UInt64)]) {
        _ = send(
            42, node: 0, Self.u32(UInt32(nodes.count)) + Self.u32(0) + nodes.flatMap { Self.u64($0) + Self.u64($1) })
    }

    func fsync(_ handle: UInt64, directory: Bool = false) -> Reply? {
        send(directory ? 30 : 20, node: 0, Self.u64(handle) + Self.u32(0) + Self.u32(0))
    }

    func fallocate(_ handle: UInt64, offset: UInt64 = 0, length: UInt64, mode: UInt32 = 0) -> Reply? {
        send(43, node: 0, Self.u64(handle) + Self.u64(offset) + Self.u64(length) + Self.u32(mode) + Self.u32(0))
    }

    func statfs(_ node: UInt64) -> Reply? {
        send(17, node: node, [])
    }

    func readlink(_ node: UInt64) -> Reply? {
        send(5, node: node, [])
    }
}

// A temporary folder of the Mac, removed when the test ends.
final class TemporaryFolder {
    let url: URL

    init() throws {
        // Short: a socket's path in it has to fit sockaddr_un.
        url = URL.temporaryDirectory.appending(
            path: "fuse-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    // A test may have taken the owner's permissions away.
    deinit {
        chmod(url.path(percentEncoded: false), 0o700)
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
        while let item = enumerator?.nextObject() as? URL {
            lchmod(item.path(percentEncoded: false), 0o700)
        }
        try? FileManager.default.removeItem(at: url)
    }

    var path: String { url.path(percentEncoded: false) }

    @discardableResult
    func write(_ text: String, to name: String) throws -> URL {
        let file = url.appending(path: name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    func contents(of name: String) -> String? {
        (try? Data(contentsOf: url.appending(path: name))).map { String(decoding: $0, as: UTF8.self) }
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appending(path: name).path(percentEncoded: false))
    }

    // Every name below the folder with its contents, for checking that nothing changed.
    func snapshot() -> [String: Data] {
        var items: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
        while let item = enumerator?.nextObject() as? URL {
            items[item.path(percentEncoded: false)] = (try? Data(contentsOf: item)) ?? Data()
        }
        return items
    }
}
