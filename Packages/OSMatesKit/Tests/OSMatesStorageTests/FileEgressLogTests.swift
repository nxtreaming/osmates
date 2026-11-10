import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

@Suite struct FileEgressLogTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "egress-\(UUID())", directoryHint: .isDirectory)
    let machine = VirtualMachineID()

    var file: URL { EgressLogs.file(of: machine, in: folder) }

    func records(_ count: Int, from start: Int = 0) -> [EgressRecord] {
        (start..<(start + count)).map { index in
            var record = EgressRecord.dns(
                "n\(index).example.com", type: "A", decision: .refused, reason: .noRule, machine: machine,
                at: Date(timeIntervalSince1970: 1_800_000_000))
            record.seq = UInt64(index)
            return record
        }
    }

    @Test func appendsWholeLines() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        try log.append(records(3), to: file)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 3)
        #expect(text.hasSuffix("\n"))
        #expect(text.contains(#""queryType":"A""#))
        #expect(text.contains(#""time":"2027-01-15T08:00:00.000Z""#))
    }

    @Test func rotatesAt8MiBKeepingFour() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog(fileLimit: 2_000, filesKept: 4)
        for batch in 0..<20 {
            try log.append(records(5, from: batch * 5), to: file)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names.count == 4)
        #expect(names.contains("\(machine).3.jsonl"))
        #expect(!names.contains("\(machine).4.jsonl"))
        #expect(EgressLogs.fileLimit == 8 << 20)
    }

    @Test func tailsAcrossRotations() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog(fileLimit: 2_000, filesKept: 4)
        for batch in 0..<6 {
            try log.append(records(5, from: batch * 5), to: file)
        }
        let tail = try log.tail(of: file, limit: 12)
        #expect(tail.map(\.seq) == Array(18..<30).map(UInt64.init))
    }

    @Test func skipsAPartialLastLine() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        try log.append(records(2), to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"time":"2027"#.utf8))
        try handle.close()
        #expect(try log.tail(of: file, limit: 10).count == 2)
    }

    @Test func purgesAfter14DaysButKeepsTheGivenIds() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        let kept = VirtualMachineID()
        let fresh = VirtualMachineID()
        for id in [machine, kept, fresh] {
            try log.append(records(1), to: EgressLogs.file(of: id, in: folder))
        }
        let old = Date.now.addingTimeInterval(-15 * 24 * 3600)
        for id in [machine, kept] {
            try FileManager.default.setAttributes(
                [.modificationDate: old], ofItemAtPath: EgressLogs.file(of: id, in: folder).path)
        }
        let removed = try log.purge(
            in: folder, writtenBefore: Date.now.addingTimeInterval(-14 * 24 * 3600), keeping: [kept])
        #expect(removed.map(\.lastPathComponent) == ["\(machine).jsonl"])
        #expect(FileManager.default.fileExists(atPath: EgressLogs.file(of: kept, in: folder).path))
        #expect(FileManager.default.fileExists(atPath: EgressLogs.file(of: fresh, in: folder).path))
    }

    // MARK: - Reading on from a position (ADR-0101 point 17)

    func seqs(_ read: EgressLogRead) throws -> [UInt64] {
        try read.lines.map { try EgressRecord.decode(line: $0).seq }
    }

    @Test func readsWhatCameAfterItsEnd() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        #expect(log.end(of: file) == .noFile)
        try log.append(records(2), to: file)
        let end = log.end(of: file)
        try log.append(records(3, from: 2), to: file)
        let read = try log.read(file, after: end, maxBytes: 1 << 20)
        #expect(try seqs(read) == [2, 3, 4] && !read.lost && !read.more)
        #expect(try log.read(file, after: read.next, maxBytes: 1 << 20).lines.isEmpty)
        #expect(read.next == log.end(of: file))
    }

    @Test func readsALogThatHadNoFileFromItsStart() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        #expect(try log.read(file, after: .noFile, maxBytes: 1 << 20) == EgressLogRead(lines: [], next: .noFile))
        try log.append(records(2), to: file)
        #expect(try seqs(try log.read(file, after: .noFile, maxBytes: 1 << 20)) == [0, 1])
    }

    // A rename keeps the file's inode, so the reader goes on in it and then in the files after it.
    @Test func followsItsFileThroughRotations() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog(fileLimit: 2_000, filesKept: 4)
        try log.append(records(5), to: file)
        let end = log.end(of: file)
        for batch in 1..<4 {
            try log.append(records(5, from: batch * 5), to: file)
        }
        let read = try log.read(file, after: end, maxBytes: 1 << 20)
        #expect(try seqs(read) == Array(5..<20).map(UInt64.init) && !read.lost)
    }

    @Test func saysWhenItsFileRotatedAway() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog(fileLimit: 2_000, filesKept: 2)
        try log.append(records(5), to: file)
        let end = log.end(of: file)
        for batch in 1..<6 {
            try log.append(records(5, from: batch * 5), to: file)
        }
        let read = try log.read(file, after: end, maxBytes: 1 << 20)
        #expect(read.lost)
        #expect(try seqs(read).last == 29 && !(try seqs(read)).contains(5))
    }

    // A line the writer has yet to end is read once it is whole; the end of the log is before it.
    @Test func leavesALineTheWriterHasYetToEnd() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        try log.append(records(1), to: file)
        let start = log.end(of: file)
        let line = try records(1, from: 1)[0].line()
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: line.prefix(10))
        #expect(log.end(of: file) == start)
        let partial = try log.read(file, after: start, maxBytes: 1 << 20)
        #expect(partial.lines.isEmpty && partial.next == start)
        try handle.write(contentsOf: line.dropFirst(10))
        try handle.close()
        #expect(try seqs(try log.read(file, after: partial.next, maxBytes: 1 << 20)) == [1])
    }

    @Test func stopsOnAWholeLineAtMaxBytes() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        try log.append(records(3), to: file)
        let size = try records(1)[0].line().count
        let read = try log.read(file, after: .noFile, maxBytes: size * 2 + 5)
        #expect(try seqs(read) == [0, 1] && read.more)
        let rest = try log.read(file, after: read.next, maxBytes: 1 << 20)
        #expect(try seqs(rest) == [2] && !rest.more)
    }

    @Test func readsNoLink() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FileEgressLog()
        let other = folder.appending(path: "other.jsonl")
        try log.append(records(2), to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        #expect(log.end(of: file) == .noFile)
        #expect(try log.read(file, after: .noFile, maxBytes: 1 << 20).lines.isEmpty)
    }
}
