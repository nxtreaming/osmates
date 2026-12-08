import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesFUSE

// The file server behind virtio-fs against what a guest's driver sends (ADR-0043, ADR-0103).
enum FUSEFuzzTargets {
    static let all: [FuzzTarget] = [FUSEFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct FUSEFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: FUSEFuzzTargets.names))), arguments: FUSEFuzzTargets.names
    )
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: FUSEFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(FUSEFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, FUSEFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(FUSEFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in FUSEFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in FUSEFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["FUSEFuzzTests"] == FUSEFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}

// FUSE requests to the server over a share that holds a file, a folder and links out to a sibling folder, by name
// and by path: lookups, opens, reads and writes, creations, renames, attributes, listings, forgets and requests cut
// short or longer than their bytes. Whatever the guest sends, nothing outside the share changes in the folder that
// holds it and the sibling, contents, modes, owners or times, and the server still completes INIT.
enum FUSEFuzz {
    static let opcodes: [UInt32] = [
        1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 20, 25, 26, 27, 28, 29, 30, 35, 36, 38, 42, 43,
        44, 45, 99,
    ]
    static let names = [
        "keep.txt", "dir", "inner.txt", "out", "rel", "..", ".", "new", "o.txt", "", "a/b",
        String(repeating: "x", count: 300),
    ]
    // aarch64 Linux's open flags: O_RDONLY, O_WRONLY, O_RDWR, with O_CREAT, O_EXCL, O_TRUNC, O_APPEND, O_DIRECTORY
    // and O_NOFOLLOW.
    static let flags: [UInt32] = [0, 1, 2, 0o100, 0o200, 0o1000, 0o2000, 0o40000, 0o100000]
    // The volume allocates what fallocate asks for, so the target asks for no more than this.
    static let allocationLimit: UInt64 = 16 << 20

    enum Operation: Int, CaseIterable {
        case lookup, open, create, read, write, release, mkdir, remove, rename, setattr, listing, forget, fallocate
        case simple, raw, initialize
    }

    // What a guest must not change: a file's contents or a link's target, its mode, owner, group and modification time.
    struct Item: Equatable {
        var mode: mode_t
        var owner: uid_t
        var group: gid_t
        var seconds: Int
        var nanoseconds: Int
        var contents: Data

        init?(_ path: String) {
            var status = stat()
            guard lstat(path, &status) == 0 else { return nil }
            mode = status.st_mode
            owner = status.st_uid
            group = status.st_gid
            seconds = status.st_mtimespec.tv_sec
            nanoseconds = status.st_mtimespec.tv_nsec
            switch status.st_mode & S_IFMT {
            case S_IFREG: contents = FileManager.default.contents(atPath: path) ?? Data()
            case S_IFLNK:
                contents = Data(((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "").utf8)
            default: contents = Data()
            }
        }
    }

    final class Session {
        // The share and the sibling, the parent's only items.
        let parent: TemporaryFolder
        let before: [String: Item]
        let server = FUSEServer(limits: FUSEServer.Limits(nodes: 64, handles: 16, directoryDescriptors: 8))
        let client: FUSEClient
        var nodes: [UInt64] = [FUSE.rootID]
        var handles: [UInt64] = []

        init() throws {
            parent = try TemporaryFolder()
            try parent.write("keep", to: "share/keep.txt")
            try parent.write("inner", to: "share/dir/inner.txt")
            try parent.write("outside", to: "sibling/o.txt")
            try parent.write("x", to: "sibling/sub/x")
            try FileManager.default.createSymbolicLink(
                atPath: parent.path + "/share/out", withDestinationPath: parent.path + "/sibling")
            try FileManager.default.createSymbolicLink(
                atPath: parent.path + "/share/rel", withDestinationPath: "../sibling")
            before = Self.outside(parent)
            client = FUSEClient(server)
            _ = server.setShares([SharedFolder(name: "work", folder: parent.url.appending(path: "share"))], outside: [])
        }

        // The parent and everything in it but the share.
        static func outside(_ parent: TemporaryFolder) -> [String: Item] {
            var items: [String: Item] = [:]
            items[""] = Item(parent.path)
            let enumerator = FileManager.default.enumerator(atPath: parent.path)
            while let name = enumerator?.nextObject() as? String {
                guard name != "share" else {
                    enumerator?.skipDescendants()
                    continue
                }
                items[name] = Item(parent.path + "/" + name)
            }
            return items
        }

        func node(_ input: inout FuzzInput) -> UInt64 {
            switch input.choice(3) {
            case 0: nodes[input.choice(nodes.count)]
            case 1: UInt64(input.choice(5))
            default: input.integer(UInt64.self)
            }
        }

        func handle(_ input: inout FuzzInput) -> UInt64 {
            guard input.flag(), !handles.isEmpty else { return input.integer(UInt64.self) }
            return handles[input.choice(handles.count)]
        }

        func name(_ input: inout FuzzInput) -> String {
            input.flag() ? names[input.choice(names.count)] : String(decoding: input.bytes(upTo: 64), as: UTF8.self)
        }

        // Keeps the nodes and handles the server gives, for the requests that follow.
        func send(_ opcode: UInt32, node: UInt64, _ body: [UInt8], room: Int = FUSEServer.maximumReply) {
            guard let reply = client.send(opcode, node: node, body, room: room), reply.error == 0 else { return }
            // fuse_entry_out for LOOKUP and MKDIR, with fuse_open_out after it for CREATE; fuse_open_out for OPEN and
            // OPENDIR.
            switch (opcode, reply.payload.count) {
            case (1, 128...), (9, 128...): nodes.append(reply.node)
            case (35, 144...):
                nodes.append(reply.node)
                handles.append(reply.u64(at: 128))
            case (14, 16...), (27, 16...): handles.append(reply.u64(at: 0))
            default: break
            }
            if nodes.count > 64 { nodes.removeFirst(nodes.count - 64) }
            if handles.count > 16 { handles.removeFirst(handles.count - 16) }
        }

        func check() {
            guard Self.outside(parent) == before else {
                fatalError("virtio-fs: a request changed something outside the share")
            }
            guard client.initialize()?.error == 0 else { fatalError("virtio-fs: the server no longer completes INIT") }
        }
    }

    // FALLOCATE's offset and length at their place in the body, cut to what the volume may allocate for a test.
    static func bounded(_ opcode: UInt32, _ body: [UInt8]) -> [UInt8] {
        guard opcode == 43, body.count >= 24 else { return body }
        var body = body
        for start in [8, 16] {
            let value = body[start..<start + 8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % allocationLimit
            body.replaceSubrange(start..<start + 8, with: FUSEClient.u64(value))
        }
        return body
    }

    static let target = FuzzTarget(
        name: "virtio-fs", maximumSize: 4096, words: [1, 2, 0x8000_0000, 4096, 1 << 20, 0o777, 0o4755],
        tokens: names.map { Array($0.utf8) + [0] }, seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let session: Session
        do {
            session = try Session()
        } catch {
            fatalError("virtio-fs: no temporary folders: \(error)")
        }
        if input.flag() { session.client.initialize() }
        while !input.isExhausted {
            step(session, &input)
        }
        session.check()
    }

    static func step(_ session: Session, _ input: inout FuzzInput) {
        let u32 = FUSEClient.u32
        let u64 = FUSEClient.u64
        let name = FUSEClient.name
        switch Operation.allCases[input.choice(Operation.allCases.count)] {
        case .lookup:
            let parent = session.node(&input)
            session.send(1, node: parent, name(session.name(&input)))
        case .open:
            let node = session.node(&input)
            let opened = input.flag() ? 27 : 14 as UInt32
            session.send(opened, node: node, u32(flags[input.choice(flags.count)]) + u32(0))
        case .create:
            let parent = session.node(&input)
            let open = flags[input.choice(flags.count)]
            let mode = input.flag() ? 0o644 : UInt32(input.integer(UInt16.self))
            session.send(35, node: parent, u32(open) + u32(mode) + u32(0) + u32(0) + name(session.name(&input)))
        case .read:
            let handle = session.handle(&input)
            let offset = input.flag() ? UInt64(input.integer(UInt16.self)) : input.integer(UInt64.self)
            let size = input.flag() ? UInt32(input.integer(UInt16.self)) : input.integer(UInt32.self)
            let room = input.flag() ? FUSEServer.maximumReply : Int(input.integer(UInt16.self))
            session.send(
                15, node: 0, u64(handle) + u64(offset) + u32(size) + u32(0) + u64(0) + u32(0) + u32(0), room: room)
        case .write:
            let handle = session.handle(&input)
            let offset = input.flag() ? UInt64(input.integer(UInt16.self)) : input.integer(UInt64.self)
            let data = input.bytes(upTo: 1024)
            let size = input.flag() ? UInt32(data.count) : input.integer(UInt32.self)
            session.send(16, node: 0, u64(handle) + u64(offset) + u32(size) + u32(0) + u64(0) + u32(0) + u32(0) + data)
        case .release:
            let directory = input.flag()
            session.send(directory ? 29 : 18, node: 0, u64(session.handle(&input)) + u32(0) + u32(0) + u64(0))
        case .mkdir:
            let parent = session.node(&input)
            let mode = input.flag() ? 0o755 : UInt32(input.integer(UInt16.self))
            session.send(9, node: parent, u32(mode) + u32(0) + name(session.name(&input)))
        case .remove:
            let directory = input.flag()
            session.send(directory ? 11 : 10, node: session.node(&input), name(session.name(&input)))
        case .rename:
            let parent = session.node(&input)
            let target = session.node(&input)
            let from = session.name(&input)
            let to = session.name(&input)
            if input.flag() {
                session.send(12, node: parent, u64(target) + name(from) + name(to))
            } else {
                let options = [0, 1, 2, 4][input.choice(4)] as UInt32
                session.send(45, node: parent, u64(target) + u32(options) + u32(0) + name(from) + name(to))
            }
        case .setattr:
            let node = session.node(&input)
            let valid = input.flag() ? [1, 8, 16, 32, 64 | 128, 512][input.choice(6)] : input.integer(UInt32.self)
            let handle = session.handle(&input)
            let size = input.flag() ? UInt64(input.integer(UInt16.self)) : input.integer(UInt64.self)
            let time = input.integer(UInt64.self)
            let nanoseconds = input.integer(UInt32.self)
            let mode = input.flag() ? 0o644 : UInt32(input.integer(UInt16.self))
            session.send(
                4, node: node,
                u32(valid) + u32(0) + u64(handle) + u64(size) + u64(0) + u64(time) + u64(time) + u64(0)
                    + u32(nanoseconds) + u32(nanoseconds) + u32(0) + u32(mode) + u32(0)
                    + u32(input.integer(UInt32.self))
                    + u32(input.integer(UInt32.self)) + u32(0))
        case .listing:
            let plus = input.flag()
            let offset = input.flag() ? UInt64(input.byte()) : input.integer(UInt64.self)
            let size = input.flag() ? UInt32(input.integer(UInt16.self)) : input.integer(UInt32.self)
            session.send(
                plus ? 44 : 28, node: 0,
                u64(session.handle(&input)) + u64(offset) + u32(size) + u32(0) + u64(0) + u32(0) + u32(0))
        case .forget:
            if input.flag() {
                session.send(2, node: session.node(&input), u64(input.flag() ? 1 : input.integer(UInt64.self)))
            } else {
                let count = input.choice(4)
                let pairs = (0..<count).flatMap { _ in u64(session.node(&input)) + u64(UInt64(input.byte())) }
                let stated = input.flag() ? UInt32(count) : input.integer(UInt32.self)
                session.send(42, node: 0, u32(stated) + u32(0) + pairs)
            }
        case .fallocate:
            let handle = session.handle(&input)
            let offset = UInt64(input.integer(UInt32.self)) % allocationLimit
            let length = UInt64(input.integer(UInt32.self)) % allocationLimit
            let mode = [0, 1, 3, 2][input.choice(4)] as UInt32
            session.send(43, node: 0, u64(handle) + u64(offset) + u64(length) + u32(mode) + u32(0))
        case .simple:
            // GETATTR, READLINK, STATFS, FLUSH, FSYNC, FSYNCDIR, DESTROY and SYMLINK, LINK, MKNOD, which take nothing
            // the others do not.
            let opcode = [3, 5, 17, 25, 20, 30, 38, 6, 13, 8][input.choice(10)] as UInt32
            let node = session.node(&input)
            session.send(opcode, node: node, bounded(opcode, u64(session.handle(&input)) + input.bytes(upTo: 64)))
        case .raw:
            let opcode = input.flag() ? opcodes[input.choice(opcodes.count)] : input.integer(UInt32.self)
            let node = session.node(&input)
            let body = bounded(opcode, input.bytes(upTo: 256))
            if input.flag() {
                // A length that disagrees with the bytes, or a request cut short.
                let length = input.flag() ? UInt32(input.integer(UInt16.self)) : UInt32(40 + body.count)
                let header = u32(length) + u32(opcode) + u64(0) + u64(node) + [UInt8](repeating: 0, count: 16)
                let request = Array((header + body).prefix(input.flag() ? Int(input.byte()) : Int.max))
                _ = session.client.exchange(request, room: input.flag() ? FUSEServer.maximumReply : Int(input.byte()))
            } else {
                session.send(opcode, node: node, body, room: input.flag() ? FUSEServer.maximumReply : Int(input.byte()))
            }
        case .initialize:
            let minor = input.flag() ? 31 : UInt32(input.byte())
            session.client.initialize(minor: minor, flags: input.integer(UInt32.self))
        }
    }

    // MARK: - Seeds, as virtiofs.exe, Linux and EDK2's VirtioFsDxe drive the server

    struct Program {
        var program = FuzzProgram()

        init() {
            program.flag(true)
        }

        mutating func operation(_ operation: Operation) {
            program.choice(operation.rawValue, of: Operation.allCases.count)
        }

        // A node the server gave earlier, by its place among them.
        mutating func node(_ index: Int, of count: Int) {
            program.choice(0, of: 3)
            program.choice(index, of: count)
        }

        mutating func name(_ name: String) {
            if let index = names.firstIndex(of: name) {
                program.flag(true)
                program.choice(index, of: names.count)
            } else {
                program.flag(false)
                program.bytes(Array(name.utf8))
            }
        }

        mutating func handle(_ index: Int, of count: Int) {
            program.flag(true)
            program.choice(index, of: count)
        }

        mutating func lookup(_ parent: (Int, Int), _ name: String) {
            operation(.lookup)
            node(parent.0, of: parent.1)
            self.name(name)
        }
    }

    static var seeds: [FuzzSeed] {
        // The share, a file in it read and written, a new file and folder, a listing, a rename and removals.
        var files = Program()
        files.lookup((0, 1), "work")
        files.lookup((1, 2), "keep.txt")
        files.operation(.open)
        files.node(2, of: 3)
        files.program.flag(false)
        files.program.choice(2, of: flags.count)
        files.operation(.read)
        files.handle(0, of: 1)
        files.program.flag(true)
        files.program.integer(UInt16(0))
        files.program.flag(true)
        files.program.integer(UInt16(4096))
        files.program.flag(true)
        files.operation(.write)
        files.handle(0, of: 1)
        files.program.flag(true)
        files.program.integer(UInt16(2))
        files.program.bytes(Array("ep it".utf8))
        files.program.flag(true)
        files.operation(.create)
        files.node(1, of: 3)
        files.program.choice(1, of: flags.count)
        files.program.flag(true)
        files.name("new")
        files.operation(.mkdir)
        files.node(1, of: 4)
        files.program.flag(true)
        files.name("a")
        files.operation(.open)
        files.node(1, of: 5)
        files.program.flag(true)
        files.program.choice(0, of: flags.count)
        files.operation(.listing)
        files.program.flag(true)
        files.program.flag(true)
        files.program.byte(0)
        files.program.flag(true)
        files.program.integer(UInt16(4096))
        files.handle(2, of: 3)
        files.operation(.rename)
        files.node(1, of: 5)
        files.node(4, of: 5)
        files.name("new")
        files.name("moved")
        files.program.flag(true)
        files.operation(.setattr)
        files.node(2, of: 5)
        files.program.flag(true)
        files.program.choice(1, of: 6)
        files.handle(0, of: 3)
        files.program.flag(true)
        files.program.integer(UInt16(2))
        files.program.integer(UInt64(1_700_000_000))
        files.program.integer(UInt32(0))
        files.program.flag(true)
        files.program.integer(UInt32(0))
        files.program.integer(UInt32(0))
        files.operation(.fallocate)
        files.handle(1, of: 3)
        files.program.integer(UInt32(0))
        files.program.integer(UInt32(8192))
        files.program.choice(2, of: 4)
        files.operation(.remove)
        files.program.flag(false)
        files.node(1, of: 5)
        files.name("keep.txt")
        files.operation(.forget)
        files.program.flag(true)
        files.node(2, of: 5)
        files.program.flag(true)

        // The links out of the share: looked up, opened, listed through, read as links, and a folder by "..".
        var links = Program()
        links.lookup((0, 1), "work")
        links.lookup((1, 2), "out")
        links.lookup((1, 3), "rel")
        links.lookup((2, 4), "o.txt")
        links.lookup((1, 4), "..")
        links.operation(.open)
        links.node(2, of: 4)
        links.program.flag(true)
        links.program.choice(0, of: flags.count)
        links.operation(.simple)
        links.program.choice(1, of: 10)
        links.node(3, of: 4)
        links.program.flag(false)
        links.program.integer(UInt64(0))
        links.program.bytes([])
        links.operation(.create)
        links.node(2, of: 4)
        links.program.choice(3, of: flags.count)
        links.program.flag(true)
        links.name("o.txt")
        links.operation(.rename)
        links.node(1, of: 4)
        links.node(2, of: 4)
        links.name("keep.txt")
        links.name("o.txt")
        links.program.flag(false)
        links.program.choice(1, of: 4)

        // Requests a driver should not send: before INIT, with lengths that disagree, cut short, an unknown opcode,
        // and INIT of an older minor.
        var broken = FuzzProgram()
        broken.flag(false)
        broken.choice(Operation.lookup.rawValue, of: Operation.allCases.count)
        broken.choice(1, of: 3)
        broken.choice(1, of: 5)
        broken.flag(true)
        broken.choice(0, of: names.count)
        broken.choice(Operation.initialize.rawValue, of: Operation.allCases.count)
        broken.flag(true)
        broken.integer(UInt32(1 << 13))
        broken.choice(Operation.raw.rawValue, of: Operation.allCases.count)
        broken.flag(true)
        broken.choice(0, of: opcodes.count)
        broken.choice(1, of: 3)
        broken.choice(1, of: 5)
        broken.bytes(Array("work".utf8))
        broken.flag(true)
        broken.flag(true)
        broken.integer(UInt16(4096))
        broken.flag(false)
        broken.flag(true)
        broken.choice(Operation.raw.rawValue, of: Operation.allCases.count)
        broken.flag(false)
        broken.integer(UInt32(99))
        broken.choice(1, of: 3)
        broken.choice(1, of: 5)
        broken.bytes([1, 2, 3])
        broken.flag(false)
        broken.flag(true)
        broken.choice(Operation.initialize.rawValue, of: Operation.allCases.count)
        broken.flag(false)
        broken.byte(26)
        broken.integer(UInt32(0))

        return [
            FuzzSeed("files", files.program.bytes), FuzzSeed("links", links.program.bytes),
            FuzzSeed("broken", broken.bytes),
        ]
    }
}
