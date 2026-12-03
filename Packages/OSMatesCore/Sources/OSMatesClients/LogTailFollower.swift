import Foundation

// What a log's newest tail adds to the tail printed before it, for `osmates vm logs --follow`. Both are read with the
// same size, so the new one starts where the old one did or later: its new lines follow the longest run of lines that
// ends the old tail and starts the new one. A line the log repeats is then not taken for the last one printed. With no
// such run, more came between two reads than a tail holds, and some lines are missing.
public struct LogTailFollower: Sendable {
    private var printed: [String]

    public init(printed tail: String) {
        printed = Self.lines(tail)
    }

    public mutating func next(_ tail: String) -> (lines: [String], missedSome: Bool) {
        let lines = Self.lines(tail)
        defer { printed = lines }
        guard !printed.isEmpty else { return (lines, false) }
        for overlap in stride(from: min(printed.count, lines.count), to: 0, by: -1)
        where lines[..<overlap].elementsEqual(printed[(printed.count - overlap)...]) {
            return (Array(lines[overlap...]), false)
        }
        return (lines, !lines.isEmpty)
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init)
    }
}
