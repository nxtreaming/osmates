import Compression
import Foundation

// The diagnostics' zip (PKWARE APPNOTE 6.3): text entries under one folder, deflated or stored, UTF-8 names, every entry
// dated at the request's date, in the order they were added (ADR-0100 points 2 and 10).
public struct DiagnosticsArchive: Sendable {
    public static let maximumDeflated = 20 << 20
    public static let maximumSize = 64 << 20
    public static let extensions = [".json", ".jsonl", ".log", ".txt", ".ips"]
    public static let endRecordSize = 22

    // One entry, checked and deflated, which the collector can weigh before it adds it.
    public struct Member: Sendable {
        public var path: String
        public var size: Int
        public var replaced: [String: Int]
        fileprivate var crc: UInt32
        fileprivate var method: UInt16
        fileprivate var stored: Data

        // Its bytes in an archive whose entries are under `folder`: the deflated text and both headers, each with the
        // whole name.
        public func archivedSize(under folder: String) -> Int {
            stored.count + 30 + 46 + 2 * (folder.utf8.count + 1 + path.utf8.count)
        }
    }

    private struct Written {
        var member: Member
        var name: Data
        var offset: Int
    }

    public let folder: String
    private let time: UInt16
    private let day: UInt16
    private var written: [Written] = []
    private var body = Data()

    public init(folder: String, date: Date, timeZone: TimeZone) {
        self.folder = folder
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(max((parts.year ?? 1980) - 1980, 0), 127)
        time = UInt16((parts.hour ?? 0) << 11 | (parts.minute ?? 0) << 5 | (parts.second ?? 0) / 2)
        day = UInt16(year << 9 | (parts.month ?? 1) << 5 | (parts.day ?? 1))
    }

    private var size: Int {
        written.reduce(0) { $0 + $1.member.size }
    }

    public var paths: [String] {
        written.map(\.member.path)
    }

    public static func isAllowedName(_ path: String) -> Bool {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty, extensions.contains(where: path.hasSuffix) else { return false }
        return segments.allSatisfy { segment in
            !segment.isEmpty && segment != "." && segment != ".."
                && segment.unicodeScalars.allSatisfy { scalar in
                    scalar.isASCII
                        && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "_"
                            || scalar == "-")
                }
        }
    }

    // A line entry has its image-like lines replaced; a JSON entry checked string by string is refused if any line
    // still matches.
    public static func member(_ entry: DiagnosticsEntry) throws -> Member {
        guard isAllowedName(entry.path) else { throw DiagnosticsArchiveError.name(entry.path) }
        var text = entry.text
        var replaced: [String: Int] = [:]
        switch entry.kind {
        case .lines:
            (text, replaced) = ImageMarkers.cleaned(lines: text)
        case .jsonLines:
            (text, replaced) = ImageMarkers.cleanedJSONLines(text)
        case .json:
            for line in text.split(separator: "\n") {
                if let format = ImageMarkers.finding(inLine: line) {
                    throw DiagnosticsArchiveError.image(entry.path, format)
                }
            }
        }
        let bytes = [UInt8](text.utf8)
        if let problem = notText(bytes) {
            throw DiagnosticsArchiveError.notText(entry.path, problem)
        }
        guard bytes.count <= maximumSize else { throw DiagnosticsArchiveError.tooLarge(entry.path) }
        let deflated = deflate(bytes)
        let stored = deflated.map { Data($0) } ?? Data(bytes)
        return Member(
            path: entry.path, size: bytes.count, replaced: replaced, crc: CRC32.checksum(bytes),
            method: deflated == nil ? 0 : 8, stored: stored)
    }

    public mutating func add(_ entry: DiagnosticsEntry) throws {
        try add(try Self.member(entry))
    }

    // No ZIP64: the bounds keep every size and offset under 4 GiB.
    public mutating func add(_ member: Member) throws {
        guard size + member.size <= Self.maximumSize else { throw DiagnosticsArchiveError.tooLarge(member.path) }
        let name = Data((folder + "/" + member.path).utf8)
        let offset = body.count
        body.append(header(signature: 0x0403_4B50, member, name: name, offset: nil))
        body.append(member.stored)
        written.append(Written(member: member, name: name, offset: offset))
    }

    public func data() -> Data {
        var archive = body
        let directoryStart = archive.count
        for entry in written {
            archive.append(header(signature: 0x0201_4B50, entry.member, name: entry.name, offset: entry.offset))
        }
        let directorySize = archive.count - directoryStart
        var end = Data()
        end.append(le32: 0x0605_4B50)
        end.append(le16: 0)
        end.append(le16: 0)
        end.append(le16: UInt16(written.count))
        end.append(le16: UInt16(written.count))
        end.append(le32: UInt32(directorySize))
        end.append(le32: UInt32(directoryStart))
        end.append(le16: 0)
        archive.append(end)
        return archive
    }

    // A local header without `offset`, a central one with it: version 2.0, UTF-8 names (bit 11), files of mode 0644
    // made on Unix.
    private func header(signature: UInt32, _ member: Member, name: Data, offset: Int?) -> Data {
        var header = Data()
        header.append(le32: signature)
        if offset != nil {
            header.append(le16: 3 << 8 | 20)
        }
        header.append(le16: 20)
        header.append(le16: 0x0800)
        header.append(le16: member.method)
        header.append(le16: time)
        header.append(le16: day)
        header.append(le32: member.crc)
        header.append(le32: UInt32(member.stored.count))
        header.append(le32: UInt32(member.size))
        header.append(le16: UInt16(name.count))
        header.append(le16: 0)
        if let offset {
            header.append(le16: 0)
            header.append(le16: 0)
            header.append(le16: 0)
            header.append(le32: UInt32(0o100644) << 16)
            header.append(le32: UInt32(offset))
        }
        header.append(name)
        return header
    }

    // Nil when deflating does not make it smaller. COMPRESSION_ZLIB is raw DEFLATE (RFC 1951), as a zip takes it.
    static func deflate(_ bytes: [UInt8]) -> [UInt8]? {
        guard !bytes.isEmpty else { return nil }
        var output = [UInt8](repeating: 0, count: bytes.count)
        let written = output.withUnsafeMutableBufferPointer { destination in
            bytes.withUnsafeBufferPointer { source in
                guard let target = destination.baseAddress, let origin = source.baseAddress else { return 0 }
                return compression_encode_buffer(target, destination.count, origin, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0, written < bytes.count else { return nil }
        return Array(output.prefix(written))
    }

    static func notText(_ bytes: [UInt8]) -> String? {
        if let control = bytes.first(where: { $0 < 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }) {
            return String(format: "it holds the control byte 0x%02x", control)
        }
        guard String(validating: bytes, as: UTF8.self) != nil else { return "it is not UTF-8" }
        return nil
    }
}

public enum DiagnosticsArchiveError: Error, Hashable, Sendable, CustomStringConvertible {
    case name(String)
    case notText(String, String)
    case image(String, String)
    case tooLarge(String)

    public var description: String {
        switch self {
        case .name(let path): "\(path) is not a name the archive takes"
        case .notText(let path, let problem): "\(path) is not text: \(problem)"
        case .image(let path, let format): "\(path) holds what looks like \(format)"
        case .tooLarge(let path): "\(path) would make the archive larger than 64 MiB"
        }
    }
}

extension Data {
    fileprivate mutating func append(le16 value: UInt16) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    fileprivate mutating func append(le32 value: UInt32) {
        append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}
