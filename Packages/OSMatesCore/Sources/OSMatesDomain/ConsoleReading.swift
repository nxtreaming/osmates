import Foundation

// Bytes of a machine's console log as one read of the file gave them, from `offset` on.
public struct ConsolePiece: Hashable, Sendable {
    public var offset: UInt64
    public var bytes: Data

    public init(offset: UInt64, bytes: Data) {
        self.offset = offset
        self.bytes = bytes
    }
}

// What lines of a guest's console say, one line at a time.
public protocol ConsoleReport: Sendable {
    init()
    mutating func read(line: Substring)
}

extension ConsoleReport {
    // Each line of `text`, the last one with or without its line break.
    public static func read(_ text: String) -> Self {
        var reading = ConsoleReading<Self>()
        reading.read(ConsolePiece(offset: 0, bytes: Data(text.utf8)))
        reading.end()
        return reading.report
    }
}

// A report kept as the console log grows: each byte is read once, so a line counts however much the guest prints after
// it. Lines end at CR or LF, as the log's own lines do (ADR-0073), and keep their first `lineLimit` bytes.
public struct ConsoleReading<Report: ConsoleReport>: Sendable {
    public private(set) var report = Report()
    // Where the next piece starts.
    public private(set) var offset: UInt64 = 0
    private var line: [UInt8] = []

    public static var lineLimit: Int { 1 << 10 }

    public init() {}

    // A piece that does not start where the last one ended is of a log a new run emptied: what the old run said no
    // longer counts.
    public mutating func read(_ piece: ConsolePiece) {
        if piece.offset != offset {
            self = Self()
            offset = piece.offset
        }
        for byte in piece.bytes {
            if byte == 0x0A || byte == 0x0D {
                endLine()
            } else if line.count < Self.lineLimit {
                line.append(byte)
            }
        }
        offset += UInt64(piece.bytes.count)
    }

    // The log ended: its last line counts without a line break.
    public mutating func end() {
        endLine()
    }

    private mutating func endLine() {
        guard !line.isEmpty else { return }
        report.read(line: Substring(String(decoding: line, as: UTF8.self)))
        line.removeAll(keepingCapacity: true)
    }
}
