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
        #expect(text.contains(#""query_type":"A""#))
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
}
