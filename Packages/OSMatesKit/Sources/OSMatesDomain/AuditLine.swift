import CryptoKit
import Foundation

// A record as one line of the trail and its hash (ADR-0098 point 4).
public enum AuditLine {
    public static let genesis = String(repeating: "0", count: 64)
    // `,"hash":"`, 64 hex digits and `"}`.
    public static let tail = 75
    public static let maximum = 16 * 1024

    private static let hashMember = Data(#","hash":""#.utf8)

    // The line ends with `\n`. A body past `maximum` keeps the record with its detail cut to its size.
    public static func encode(_ record: AuditRecord) throws -> (line: Data, hash: String) {
        let encoded = try encoded(record)
        return (encoded.line, encoded.hash)
    }

    // With the record as the line holds it, its detail cut when the body was past `maximum`.
    public static func encoded(_ record: AuditRecord) throws -> (line: Data, hash: String, written: AuditRecord) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Escaped before it is hashed, so a guest's string holds no line separator (ADR-0130).
        var written = record
        var body = GuestText.escapedJSON(try encoder.encode(record))
        if body.count > maximum {
            written.detail = ["truncated": .integer(Int64(body.count))]
            body = GuestText.escapedJSON(try encoder.encode(written))
        }
        let hash = AuditDigest.sha256Hex(body)
        var line = body.dropLast()
        line.append(hashMember)
        line.append(Data(hash.utf8))
        line.append(Data(#""}"#.utf8))
        line.append(0x0A)
        return (Data(line), hash, written)
    }

    // A line without its `\n`. The hash is of the bytes as they are, never of the record decoded and encoded again, so
    // no canonical JSON is needed and no guest string can change what is hashed.
    public static func parse(_ line: Data) -> Result<AuditParsedLine, AuditLineProblem> {
        let line = Data(line)
        guard line.count > tail, line.last == UInt8(ascii: "}") else { return .failure(.incomplete) }
        let suffix = line.suffix(tail)
        guard suffix.prefix(hashMember.count) == hashMember,
            suffix.suffix(2) == Data(#""}"#.utf8)
        else { return .failure(.notARecord(hash: nil)) }
        let hash = String(decoding: suffix.dropFirst(hashMember.count).prefix(64), as: UTF8.self)
        guard hash.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            return .failure(.notARecord(hash: nil))
        }
        var body = line.prefix(line.count - tail)
        body.append(UInt8(ascii: "}"))
        guard let record = try? JSONDecoder().decode(AuditRecord.self, from: body) else {
            return .failure(.notARecord(hash: hash))
        }
        return .success(AuditParsedLine(record: record, hash: hash, intact: AuditDigest.sha256Hex(body) == hash))
    }

    // Lines of a file's bytes, and the bytes after its last `\n`, if any.
    public static func lines(of data: Data) -> (lines: [Data], rest: Data?) {
        var lines: [Data] = []
        var start = data.startIndex
        while let end = data[start...].firstIndex(of: 0x0A) {
            lines.append(data[start..<end])
            start = data.index(after: end)
        }
        return (lines, start < data.endIndex ? data[start...] : nil)
    }
}

public struct AuditParsedLine: Hashable, Sendable {
    public var record: AuditRecord
    public var hash: String
    // The stored hash is the line's.
    public var intact: Bool
}

// A line of the trail as `audit show --json` prints it: the record's members and its hash (ADR-0130).
public struct AuditTrailLine: Codable, Hashable, Sendable {
    public var record: AuditRecord
    public var hash: String

    private enum CodingKeys: String, CodingKey {
        case hash
    }

    public init(from decoder: any Decoder) throws {
        record = try AuditRecord(from: decoder)
        hash = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .hash)
    }

    public func encode(to encoder: any Encoder) throws {
        try record.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hash, forKey: .hash)
    }
}

public enum AuditLineProblem: Error, Hashable, Sendable {
    // No hash member at its end: a line cut short.
    case incomplete
    // Not a record; the stored hash when the line still ends with one.
    case notARecord(hash: String?)
}

public enum AuditDigest {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
