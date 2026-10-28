import Foundation
import OSMatesDomain
import Testing

// A trail as osmatesd writes it: files that each begin with a `file` record linked to the file before.
struct AuditTrailBuilder {
    private(set) var files: [(name: String, lines: [Data])] = []
    private(set) var seq: UInt64 = 0
    private(set) var hash = AuditLine.genesis
    var date = Date(timeIntervalSince1970: 1_790_000_000)
    var pid: Int64 = 4242

    // A trail of files with `records` records each after their file record.
    init(files counts: [Int] = []) {
        for count in counts {
            file()
            for _ in 0..<count {
                record()
            }
        }
    }

    mutating func file(named name: String? = nil, found: String = "complete") {
        var detail: [String: AuditValue] = ["found": AuditValue(found), "pid": .integer(pid)]
        if let previous = files.last {
            detail["previous"] = AuditValue(previous.name)
            detail["previousSeq"] = AuditValue(seq)
            detail["previousHash"] = AuditValue(hash)
        }
        files.append((name ?? AuditFile.name(first: seq + 1, at: date), []))
        append(type: .file, op: nil, detail: detail)
    }

    mutating func record(op: String = "info", detail: [String: AuditValue] = [:]) {
        append(type: .call, op: op, detail: detail)
    }

    mutating func append(type: AuditRecordType, op: String?, detail: [String: AuditValue]) {
        date.addTimeInterval(1)
        let record = AuditRecord(
            seq: seq + 1, time: AuditRecord.time(date), type: type, by: .osmatesd, op: op, detail: detail, prev: hash)
        guard let (line, hash) = try? AuditLine.encode(record) else {
            Issue.record("Record \(record.seq) cannot be encoded.")
            return
        }
        files[files.count - 1].lines.append(line)
        seq += 1
        self.hash = hash
    }

    var auditFiles: [AuditFile] {
        files.map { AuditFile(name: $0.name, data: $0.lines.reduce(Data(), +)) }
    }

    // The line without its `\n`, 1-based.
    func line(_ number: Int, of file: Int = 0) -> Data {
        files[file].lines[number - 1].dropLast()
    }

    mutating func replace(_ number: Int, of file: Int = 0, with line: Data) {
        files[file].lines[number - 1] = line
    }

    mutating func remove(_ number: Int, of file: Int = 0) {
        files[file].lines.remove(at: number - 1)
    }

    mutating func removeFile(_ index: Int) {
        files.remove(at: index)
    }

    mutating func rename(_ index: Int, to name: String) {
        files[index].name = name
    }

    func record(at number: Int, of file: Int = 0) throws -> AuditParsedLine {
        try AuditLine.parse(line(number, of: file)).get()
    }

    func head(source: AuditHead.Source = .osmatesd) -> AuditHead {
        AuditHead(seq: seq, hash: hash, file: files.last?.name ?? "", source: source)
    }
}
