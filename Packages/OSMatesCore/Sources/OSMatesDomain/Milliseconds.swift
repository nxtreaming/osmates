import Foundation

// Duration encodes as [high, low] attoseconds, whose low half passes what a JSON number holds exactly (ADR-0130).
public struct Milliseconds: Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public var count: Int64

    public init(_ count: Int64) {
        self.count = count
    }

    // To the nearest millisecond.
    public init(_ duration: Duration) {
        count = Int64((Double(duration / .microseconds(1)) / 1000).rounded())
    }

    public static func milliseconds(_ count: Int64) -> Milliseconds {
        Milliseconds(count)
    }

    public var duration: Duration {
        .milliseconds(count)
    }

    // As a sentence says it.
    public var wholeSeconds: Int64 {
        Int64((Double(count) / 1000).rounded())
    }

    public init(from decoder: any Decoder) throws {
        count = try decoder.singleValueContainer().decode(Int64.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(count)
    }

    public static func < (lhs: Milliseconds, rhs: Milliseconds) -> Bool {
        lhs.count < rhs.count
    }

    public var description: String {
        "\(count) ms"
    }
}
