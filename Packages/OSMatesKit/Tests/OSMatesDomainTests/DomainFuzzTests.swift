import CryptoKit
import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesDomain

// What osmatesd reads of a guest: the agent's workspace stream and the patch made of it, a guest's SSH host keys, a
// macOS disk's GPT; what the app reads of a recording: a cast's output as text (ADR-0103); what the reader child
// reads of a handed Windows ISO: its UDF volume and its WIM's image list (ADR-0115); what the app reads of the
// person's crash reports for a summary (ADR-0126); the boot check of another app's disk and of an unpacked image
// (ADR-0117); checksums and user-data a person or an MCP client gives; the cast osmatesd writes of a program's output;
// the console text diagnostics keep; a desktop creation's console lines (ADR-0136) and the template for agents'
// (ADR-0162); what a helper reads of another Mac and the app of its helper (ADR-0151); a macOS guest's
// `softwareupdate --list` (ADR-0133); a Windows machine's variable store before a firmware update (ADR-0172); a
// view's messages between two Macs; a browser's passkey at the tailnet name (ADR-0174); Windows PowerShell's
// standard error from a guest's command; a registry's manifest and config for a pulled template (ADR-0186); a USB
// device's descriptors and strings (ADR-0191); an audit export read back from a collector's folder (ADR-0196); and a
// registry's cosign signature of an organization's image (ADR-0197); and a guest agent's report of its desktop's
// layout (ADR-0226).
enum DomainFuzzTargets {
    static let all: [FuzzTarget] = [
        WorkspaceStreamFuzz.target, SSHHostKeyFuzz.target, GPTFuzz.target, AsciicastTextFuzz.target, UDFFuzz.target,
        WIMListFuzz.target, CrashSummaryFuzz.target, EFIBootCheckFuzz.target, ImageChecksumFuzz.target,
        UserDataFuzz.target, CastWriterFuzz.target, DiagnosticsTextFuzz.target, DesktopSetUpConsoleFuzz.target,
        PairingMessageFuzz.target, DeviceMessageFuzz.target, TemplateSealConsoleFuzz.target,
        SoftwareUpdateListingFuzz.target, VariableStoreLayoutFuzz.target, ViewMessageFuzz.target, WebAuthnFuzz.target,
        PowerShellStandardErrorFuzz.target, MachineImageFuzz.target, OAuthFormsFuzz.target, USBDescriptorsFuzz.target,
        AuditExportFuzz.target, ImageSignatureFuzz.target, DisplayLayoutFuzz.target,
    ]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct DomainFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: DomainFuzzTargets.names))),
        arguments: DomainFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: DomainFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(DomainFuzzTargets.named(campaign.target), campaign)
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
        guard let (name, file) = FuzzCampaign.replay, DomainFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(DomainFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in DomainFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in DomainFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["DomainFuzzTests"] == DomainFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}

// `osmates-agent workspace changes` as it reaches osmatesd, in pieces of a size the input picks, then the patch of each
// change it names, against old contents from the input. Each section's `diff --git` line is one line that reads back
// to the change's path on both sides.
enum WorkspaceStreamFuzz {
    static let target = FuzzTarget(
        name: "workspace-stream", maximumSize: 16384,
        words: [0, 1, 64 << 10, (64 << 10) + 1, UInt64(WorkspaceLimits.fileBytes)],
        tokens: [
            "\"path\":", "\"change\":", "\"kind\":", "\"size\":", "\"sha256\":", "\"target\":", "\"leftOut\":",
            "\"end\":true", "\"scanned\":", "\"added\"", "\"modified\"", "\"deleted\"", "\"link\"", "\"file\"",
            "\\u0000", "\\n", "\\\"", ".git/", "../",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let format: GitObjectFormat = input.flag() ? .sha256 : .sha1
        let old = input.bytes(upTo: 4096)
        let piece = Int(input.integer(UInt16.self)) % 4096 + 1
        let data = Data(input.rest())
        var stream = WorkspaceStream()
        var records: [WorkspaceStream.Record] = []
        var offset = 0
        do {
            while offset < data.count {
                records += try stream.read(data.subdata(in: offset..<min(offset + piece, data.count)))
                offset += piece
            }
            try stream.finish()
        } catch {
            guard error is WorkspaceError else { fatalError("workspace-stream: it threw \(error)") }
        }
        var change: WorkspaceChange?
        var body: [UInt8] = []
        for record in records {
            switch record {
            case .change(let next):
                if let change, !change.hasBody { patch(change, body: [], old: old, format: format) }
                change = next
                body = []
            case .body(let bytes):
                body += bytes
            case .bodyEnd:
                if let change { patch(change, body: body, old: old, format: format) }
                change = nil
            case .leftOut, .end:
                break
            }
        }
        if let change, !change.hasBody { patch(change, body: [], old: old, format: format) }
    }

    static func name(_ content: [UInt8], _ format: GitObjectFormat) -> String {
        String(SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined().prefix(format.nameLength))
    }

    static func patch(_ change: WorkspaceChange, body: [UInt8], old: [UInt8], format: GitObjectFormat) {
        let content = change.kind == .link ? Array((change.target ?? "").utf8) : body
        let mode: GitFileMode = change.kind == .link ? .link : change.executable ? .executable : .regular
        let new =
            change.change == .deleted ? nil : GitPatchSide(mode: mode, content: content, name: name(content, format))
        let before = change.change == .added ? nil : GitPatchSide(mode: .regular, content: old, name: name(old, format))
        let section: [UInt8]
        do {
            section = try GitPatch.section(GitPatchFile(path: change.path, old: before, new: new), format: format)
        } catch {
            return
        }
        guard !section.isEmpty else { return }
        let line = Array(section.prefix { $0 != UInt8(ascii: "\n") })
        let prefix = Array("diff --git ".utf8)
        guard line.starts(with: prefix), !line.contains(where: { $0 < 0x20 || $0 == 0x7F }),
            let read = names(Array(line.dropFirst(prefix.count))),
            read.0 == Array(("a/" + change.path).utf8), read.1 == Array(("b/" + change.path).utf8)
        else { fatalError("workspace-stream: a diff --git line that does not name its path") }
    }

    // The two names of a `diff --git` line, each read back from git's quoting or split in the middle as git does.
    static func names(_ text: [UInt8]) -> ([UInt8], [UInt8])? {
        if text.first == UInt8(ascii: "\"") {
            guard let first = unquoted(text), first.1.first == UInt8(ascii: " "),
                let second = unquoted(Array(first.1.dropFirst())), second.1.isEmpty
            else { return nil }
            return (first.0, second.0)
        }
        guard text.count % 2 == 1, text[text.count / 2] == UInt8(ascii: " ") else { return nil }
        return (Array(text[..<(text.count / 2)]), Array(text[(text.count / 2 + 1)...]))
    }

    // A C-style quoted name and what follows it.
    static func unquoted(_ text: [UInt8]) -> ([UInt8], ArraySlice<UInt8>)? {
        guard text.first == UInt8(ascii: "\"") else { return nil }
        let letters: [UInt8: UInt8] = [
            UInt8(ascii: "a"): 0x07, UInt8(ascii: "b"): 0x08, UInt8(ascii: "t"): 0x09, UInt8(ascii: "n"): 0x0A,
            UInt8(ascii: "v"): 0x0B, UInt8(ascii: "f"): 0x0C, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "\""): 0x22,
            UInt8(ascii: "\\"): 0x5C,
        ]
        var name: [UInt8] = []
        var index = 1
        while index < text.count {
            let byte = text[index]
            switch byte {
            case UInt8(ascii: "\""):
                return (name, text[(index + 1)...])
            case UInt8(ascii: "\\"):
                guard index + 1 < text.count else { return nil }
                if let letter = letters[text[index + 1]] {
                    name.append(letter)
                    index += 2
                } else {
                    guard index + 3 < text.count else { return nil }
                    let digits = text[(index + 1)...(index + 3)].map { Int($0) - Int(UInt8(ascii: "0")) }
                    guard digits.allSatisfy({ (0...7).contains($0) }) else { return nil }
                    name.append(UInt8(truncatingIfNeeded: digits[0] << 6 | digits[1] << 3 | digits[2]))
                    index += 4
                }
            default:
                name.append(byte)
                index += 1
            }
        }
        return nil
    }

    static func record(_ fields: [String: Any]) -> Data {
        guard let json = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else {
            fatalError("workspace-stream: a seed that is not JSON")
        }
        return Data(withUnsafeBytes(of: UInt32(json.count).bigEndian, Array.init)) + json
    }

    static func file(_ path: String, _ body: String, change: String = "added", executable: Bool = false) -> Data {
        let bytes = Data(body.utf8)
        return record([
            "path": path, "change": change, "kind": "file", "executable": executable, "size": bytes.count,
            "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
        ]) + bytes
    }

    static func program(format: GitObjectFormat = .sha1, old: String, piece: UInt16, _ stream: Data) -> [UInt8] {
        var program = FuzzProgram()
        program.flag(format == .sha256)
        program.bytes(Array(old.utf8))
        program.integer(piece)
        program.rest([UInt8](stream))
        return program.bytes
    }

    // The stream WorkspaceStreamTests reads: files added and changed, one executable, a link, a deletion, a file left
    // out, paths with spaces, quotes and bytes past ASCII, binary content, and the end.
    static var seeds: [FuzzSeed] {
        let end = record(["end": true, "scanned": 9])
        return [
            FuzzSeed(
                "changes",
                program(
                    old: "int a;\nint b;\n", piece: 6,
                    file("src/a.c", "int a;\n") + file("src/b.c", "int a;\nint c;\n", change: "modified")
                        + file("run.sh", "#!/bin/sh\necho hi", executable: true)
                        + record(["path": "gone.txt", "change": "deleted", "kind": "file", "size": 0])
                        + record(["path": "latest", "change": "added", "kind": "link", "target": "src/a.c"])
                        + record(["leftOut": "big.bin", "reason": "over 100 MiB"]) + end)),
            FuzzSeed(
                "quoted-paths",
                program(
                    format: .sha256, old: "", piece: 4095,
                    file("dir/a b é.txt", "x\n") + file("tab\there \"q\" \\.txt", "y")
                        + file("bin/data", "\u{0}\u{1}\u{2}binary", change: "modified") + end)),
        ]
    }
}

// A line from a guest's host key file, as osmatesd reads it through the agent, then the lines the host writes of the
// key it took: each a line without control characters, which reads back to the same key.
enum SSHHostKeyFuzz {
    static let target = FuzzTarget(
        name: "ssh-host-key", maximumSize: Int(SSHHostKeys.maximumFileSize),
        words: [11, 19, 32, 51, UInt64(SSHPublicKey.maximumBlobSize)],
        tokens: SSHPublicKey.types.sorted().map { Array($0.utf8) } + [Array(" ".utf8), Array("=".utf8), [0x0D, 0x0A]],
        seeds: seeds
    ) { bytes in
        guard let key = try? SSHPublicKey(Data(bytes)) else { return }
        for line in [key.line, key.knownHostsLine(alias: "osmates-debian")] {
            guard !line.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                fatalError("ssh-host-key: a line the host writes holds a control character")
            }
        }
        guard (try? SSHPublicKey(line: key.line)) == key else {
            fatalError("ssh-host-key: a key's line does not read back to the key")
        }
    }

    // One for each type, as ssh-keygen writes them, with a comment and the line's end.
    static var seeds: [FuzzSeed] {
        let p384 = (try? P384.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 48)))?.publicKey
        let p521 = (try? P521.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 66)))?.publicKey
        return [
            FuzzSeed("ed25519", Array((SSHKeyLines.ed25519 + "\n").utf8)),
            FuzzSeed("ecdsa-p256", Array((SSHKeyLines.ecdsa + "\r\n").utf8)),
            FuzzSeed("ecdsa-p384", Array((ecdsa("nistp384", p384?.x963Representation) + "\n").utf8)),
            FuzzSeed("ecdsa-p521", Array((ecdsa("nistp521", p521?.x963Representation) + "\r\n").utf8)),
            FuzzSeed("rsa", Array((SSHKeyLines.rsa + "\n").utf8)),
        ]
    }

    // RFC 5656 3.1's blob: the type, the curve's name and the public point, uncompressed.
    static func ecdsa(_ curve: String, _ point: Data?) -> String {
        guard let point else { fatalError("ssh-host-key: no \(curve) key") }
        let blob = [Data("ecdsa-sha2-\(curve)".utf8), Data(curve.utf8), point].reduce(into: Data()) { blob, field in
            blob.append(contentsOf: withUnsafeBytes(of: UInt32(field.count).bigEndian, Array.init))
            blob.append(field)
        }
        return "ecdsa-sha2-\(curve) \(blob.base64EncodedString()) root@fixture"
    }
}

// A macOS disk's head and partition array as an untrusted guest left them, patched in the MBR, the primary header and
// the array, with the checksums made right again or not, then read and planned for a larger disk. Partitions lie
// between the usable blocks and apart; the plan's moves and writes lie inside the disk; the grown table reads back
// with the plan's partitions.
enum GPTFuzz {
    static let sizes: [UInt64] = [64 << 30, 80 << 30, (2 << 40) + (512 << 20)]

    enum Layout: Int, CaseIterable {
        case appleSilicon, systemOnly, windows
    }

    static func entries(_ layout: Layout, diskSize: UInt64, sectorSize: UInt64) -> [SyntheticGPT.Entry] {
        switch layout {
        case .appleSilicon:
            return SyntheticGPT.appleSilicon(diskSize: diskSize, sectorSize: sectorSize)
        case .systemOnly:
            let first = 40_960 / sectorSize
            return [SyntheticGPT.Entry(type: PartitionType.appleAPFS, first: first, last: diskSize / sectorSize / 2)]
        case .windows:
            let blocks = (1 << 30) / sectorSize
            return [
                SyntheticGPT.Entry(type: PartitionType.efiSystem, first: 2048, last: 2048 + blocks / 4 - 1),
                SyntheticGPT.Entry(type: PartitionType.basicData, first: 2048 + blocks / 4, last: 2048 + blocks * 8),
            ]
        }
    }

    // A layout's disk at a sector size and a size: its first blocks, through the primary array, and its other writes.
    // Built once for each, as most inputs share them.
    struct Built {
        var front: [UInt8]
        var backup: [(offset: UInt64, bytes: Data)]
    }

    static let cache = Mutex<[String: Built]>([:])

    static func base(_ layout: Layout, sectorSize: UInt64, size: UInt64) -> Built {
        let key = "\(layout.rawValue)-\(sectorSize)-\(size)"
        if let found = cache.withLock({ $0[key] }) { return found }
        let writes = SyntheticGPT.writes(
            sectorSize: sectorSize, diskSize: size, entries: entries(layout, diskSize: size, sectorSize: sectorSize))
        let length = max(GUIDPartitionTable.headLength, Int(2 * sectorSize) + 128 * 128)
        let made = Built(
            front: [UInt8](SyntheticGPT.read(writes, at: 0, length: length)), backup: Array(writes.dropFirst(3)))
        cache.withLock { $0[key] = made }
        return made
    }

    static let target = FuzzTarget(
        name: "gpt", maximumSize: 4096,
        words: [1, 2, 34, 92, 128, 1024, 4096, 0xEE, UInt64(UInt32.max), 1 << 32],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let sectorSize: UInt64 = input.flag() ? 4096 : 512
        let layout = Layout.allCases[input.choice(Layout.allCases.count)]
        let built = sizes[input.choice(sizes.count)]
        let diskSize = input.flag() ? built : input.integer(UInt64.self) >> UInt64(input.choice(40))
        let growth = UInt64(input.integer(UInt16.self)) + 1
        let fixesChecksums = input.flag()
        let made = base(layout, sectorSize: sectorSize, size: built)
        let arrayStart = Int(2 * sectorSize)
        var front = made.front
        let header = Int(sectorSize)
        input.patch(&front, regions: [446..<512, header..<header + 92, arrayStart..<arrayStart + 128 * 128])
        if fixesChecksums { fixChecksums(&front, header: header) }
        let disk = [(offset: UInt64(0), bytes: Data(front))] + made.backup
        let head = SyntheticGPT.read(disk, at: 0, length: GUIDPartitionTable.headLength)
        guard let location = try? GUIDPartitionTable.locate(head: head, diskSize: diskSize) else { return }
        let entries = SyntheticGPT.read(disk, at: location.entries.lowerBound, length: location.entries.count)
        guard let table = try? GUIDPartitionTable.parse(head: head, entries: entries, diskSize: diskSize) else {
            return
        }
        check(table)
        // As the library asks for a growth: whole MiB past the disk's size, up to the largest disk.
        let megabytes = diskSize >> 20 + growth
        guard megabytes <= UInt64.max >> 20 else { return }
        let size = megabytes << 20
        guard size > diskSize, size <= MachineConfiguration.maximumDiskSize,
            let plan = try? MacOSDiskLayout.growthPlan(table, to: size)
        else { return }
        check(plan, from: diskSize, to: size)
    }

    // The entries' checksum over the array the header names, then the header's own.
    static func fixChecksums(_ front: inout [UInt8], header: Int) {
        let count = Int(GUIDPartitionTable.read32(front, header + 80))
        let entrySize = Int(GUIDPartitionTable.read32(front, header + 84))
        let entriesAt = Int(clamping: GUIDPartitionTable.read64(front, header + 72)) &* header
        if count > 0, entrySize > 0, count <= 1024, entrySize <= 4096, entriesAt >= 0,
            entriesAt <= front.count - count * entrySize
        {
            let crc = CRC32.checksum(Array(front[entriesAt..<entriesAt + count * entrySize]))
            front.replaceSubrange(header + 88..<header + 92, with: GUIDPartitionTable.bytes(crc))
        }
        let size = Int(GUIDPartitionTable.read32(front, header + 12))
        guard (92...header).contains(size) else { return }
        front.replaceSubrange(header + 16..<header + 20, with: [0, 0, 0, 0])
        let crc = CRC32.checksum(Array(front[header..<header + size]))
        front.replaceSubrange(header + 16..<header + 20, with: GUIDPartitionTable.bytes(crc))
    }

    static func check(_ table: GUIDPartitionTable) {
        let ordered = table.partitions.sorted { $0.first < $1.first }
        for (index, partition) in ordered.enumerated() {
            guard partition.first >= table.firstUsable, partition.first <= partition.last,
                partition.last <= table.lastUsable
            else { fatalError("gpt: a partition outside the usable blocks") }
            if index > 0, ordered[index - 1].last >= partition.first {
                fatalError("gpt: partitions that overlap")
            }
        }
    }

    static func check(_ plan: MacOSDiskGrowth, from old: UInt64, to size: UInt64) {
        guard plan.oldBackup.upperBound <= old else { fatalError("gpt: the old backup lies past the old disk") }
        if let move = plan.move {
            guard move.from.upperBound <= old, move.to.upperBound <= size, move.from.count == move.to.count,
                move.to.lowerBound >= move.from.lowerBound
            else { fatalError("gpt: a move outside the disks") }
        }
        let writes = plan.table.encoded(diskSize: size)
        for write in writes where write.offset > size || UInt64(write.bytes.count) > size - write.offset {
            fatalError("gpt: a write past the grown disk")
        }
        check(plan.table)
        guard let grown = try? SyntheticGPT.parsed(writes, diskSize: size), grown.partitions == plan.table.partitions
        else { fatalError("gpt: the grown table does not read back") }
    }

    static func program(sectorSize: UInt64, layout: Layout, size: Int, growth: UInt16, _ patches: [(Int, Int, [UInt8])])
        -> [UInt8]
    {
        var program = FuzzProgram()
        program.flag(sectorSize == 4096)
        program.choice(layout.rawValue, of: Layout.allCases.count)
        program.choice(size, of: sizes.count)
        program.flag(true)
        program.integer(growth)
        program.flag(true)
        for (region, offset, bytes) in patches {
            program.patch(region: region, of: 3, offset: offset, bytes)
        }
        return program.bytes
    }

    // Apple silicon's layout at both sector sizes, growing by a little and by much; a disk of the system container
    // alone; Windows' layout, which macOS does not grow; and a partition moved past the usable end.
    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("apple-silicon-512", program(sectorSize: 512, layout: .appleSilicon, size: 0, growth: 1023, [])),
            FuzzSeed("apple-silicon-4096", program(sectorSize: 4096, layout: .appleSilicon, size: 1, growth: 4, [])),
            FuzzSeed("system-only", program(sectorSize: 512, layout: .systemOnly, size: 0, growth: 65535, [])),
            FuzzSeed("windows", program(sectorSize: 512, layout: .windows, size: 2, growth: 10, [])),
            FuzzSeed(
                "past-the-end",
                program(sectorSize: 512, layout: .appleSilicon, size: 0, growth: 1, [(2, 2 * 128 + 40, [0xFF, 0xFF])])),
        ]
    }
}

// A recording's cast as the app reads it, in a size the reader may have cut: the text's lines hold no escape, no C0
// control but a tab, no C1 control and no bidi control, and stay within the limits (ADR-0107 point 12).
enum AsciicastTextFuzz {
    static let limit = 4096
    static let lineLimit = 512

    static let target = FuzzTarget(
        name: "cast-text", maximumSize: 16384,
        tokens: [
            #"\u001b"#, #"\u009b"#, #"\u009d"#, #"\u0090"#, #"\u009c"#, #"\u0007"#, #"\r"#, #"\n"#, #"\b"#, #"\t"#,
            #"\u202e"#, #""o""#, #""m""#, "[0.5,", "]\n", #""version":2"#,
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let isCut = input.flag()
        guard let text = try? AsciicastText.render(Data(input.rest()), isCut: isCut, limit: limit, lineLimit: lineLimit)
        else { return }
        var total = 0
        for line in text.lines {
            let shown: String
            switch line {
            case .text(let words): shown = words
            case .marker(let words): shown = words
            }
            for scalar in shown.unicodeScalars {
                let value = scalar.value
                guard value != 0x1B, value >= 0x20 || value == 0x09, !(0x7F...0x9F).contains(value),
                    !scalar.properties.isBidiControl
                else { fatalError("cast-text: a line holds U+\(String(value, radix: 16))") }
            }
            if case .text = line, shown.utf8.count > lineLimit + AsciicastText.lineCutMark.utf8.count {
                fatalError("cast-text: a line past its limit")
            }
            total += shown.utf8.count
        }
        guard total <= limit else { fatalError("cast-text: text past its limit") }
    }

    static func cast(_ events: [(String, String)], cut: Bool = false) -> [UInt8] {
        var data = #"{"height":24,"timestamp":1,"title":"sh","version":2,"width":80}"# + "\n"
        for (index, (code, text)) in events.enumerated() {
            let encoded = (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
            data += "[\(Double(index) / 10),\"\(code)\",\(encoded)]\n"
        }
        var program = FuzzProgram()
        program.flag(cut)
        program.rest(Array(data.utf8))
        return program.bytes
    }

    // Plain output, colours, cursor moves, a carriage return over a line, OSC 52 in both forms, UTF-8 cut short, a
    // bidi override, markers, and a cast the reader cut in its last line.
    static var seeds: [FuzzSeed] {
        let cut = Array(cast([("o", "hello\r\n"), ("o", "world\r\n")]).dropLast(6))
        var cutProgram = FuzzProgram()
        cutProgram.flag(true)
        cutProgram.rest(Array(cut.dropFirst()))
        return [
            FuzzSeed("plain", cast([("o", "hello\r\n"), ("o", "world\r\n"), ("m", "exit 0")])),
            FuzzSeed("sgr", cast([("o", "\u{1B}[1;31mred\u{1B}[0m\r\n")])),
            FuzzSeed("cursor", cast([("o", "\u{1B}[2J\u{1B}[H\u{1B}[10;5Hmoved\u{1B}[K\r\n")])),
            FuzzSeed("carriage-return", cast([("o", "progress 10%\rprogress 100%\r\n"), ("o", "a\tb\u{8}c\r\n")])),
            FuzzSeed(
                "osc-52",
                cast([("o", "\u{1B}]52;c;aGk=\u{7}x\u{9D}52;c;aGk=\u{9C}y\u{1B}]0;title\u{1B}\\z\r\n")])),
            FuzzSeed("dcs-apc", cast([("o", "\u{1B}Pq#0\u{1B}\\\u{9F}apc\u{9C}\u{98}sos\u{9C}\u{9E}pm\u{9C}ok\r\n")])),
            FuzzSeed("cut-utf8", cast([("o", "caf\u{FFFD}\r\n")])),
            FuzzSeed("bidi", cast([("o", "abc\u{202E}fed\u{2066}\r\n")])),
            FuzzSeed(
                "markers", cast([("o", "out"), ("m", "output cut"), ("m", "exit 1, 3 control strings left out")])),
            FuzzSeed("reader-cut", cutProgram.bytes),
        ]
    }
}

// A crash report of any process of the person, mutated: a summary it makes passes the envelope's check, fits in 64 KiB
// and holds no path or name of planted.ips that the charset refuses. A name of letters can reach a summary only as a
// symbol or a name of an image under Apple's folders, which a real report takes from Apple's binaries.
enum CrashSummaryFuzz {
    static let refused = [
        "/Users/", "/Volumes/", "/private/", "~/", "Jane Appleseed's MacBook Pro",
        "/Users/janeappleseed/Projects/acme/secrets.txt",
    ]

    static let target = FuzzTarget(
        name: "crash-summary", maximumSize: 65536,
        tokens: [
            "\"bug_type\":\"309\"", "\"procName\":", "\"coalitionName\":", "\"usedImages\":", "\"imageIndex\":",
            "\"imageOffset\":", "\"symbol\":", "\"faultingThread\":", "\"lastExceptionBacktrace\":", "\"rawCodes\":",
            "\"subtype\":", "\"termination\":", "\"path\":\"/System/", "\"name\":\"OSMates\"", " at 0x", "0x00001075f",
            "com.osmates.OSMates.Worker", "com.apple.Virtualization.", "\\u0000", "\\/",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let text = String(decoding: bytes, as: UTF8.self)
        guard case .summary(let summary, let mac, _) = CrashSummary.make(ips: text, appVersion: "0.1.0") else {
            return
        }
        let envelope = ReportEnvelope(
            id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
            app: ReportApp(version: "0.1.0", channel: .release), mac: mac, crash: summary)
        do {
            try envelope.check()
        } catch {
            fatalError("crash-summary: a summary that fails its check: \(error)")
        }
        guard let data = try? envelope.encoded() else { fatalError("crash-summary: a summary past 64 KiB") }
        let encoded = String(decoding: data, as: UTF8.self)
        for planted in refused where encoded.contains(planted) {
            fatalError("crash-summary: a summary holds \(planted)")
        }
    }

    static var seeds: [FuzzSeed] {
        [
            ("planted", "Fixtures/Reports/planted.ips"),
            (
                "virtualization",
                "Fixtures/Diagnostics/user/com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips"
            ),
            ("worker", "Fixtures/Diagnostics/user/OSMatesWorker-2026-10-27-221501.ips"),
        ].compactMap { label, path in
            Bundle.module.url(forResource: path, withExtension: nil).flatMap { try? Data(contentsOf: $0) }.map {
                FuzzSeed(label, [UInt8]($0))
            }
        }
    }
}
