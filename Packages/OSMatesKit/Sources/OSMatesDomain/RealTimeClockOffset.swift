import Foundation

// The offset of a machine's real-time clock from the Mac's UTC clock, which its bundle keeps (ADR-0065).
public struct RealTimeClockOffset: Hashable, Sendable {
    public var seconds: Int64

    public init(seconds: Int64) {
        self.seconds = seconds
    }

    // No zone is more than 14 hours from UTC.
    private static let zoneOffsets: ClosedRange<Int64> = -14 * 3600...14 * 3600

    // A guest's local time less UTC, as Windows reports it, which its clock keeps; nil beyond any zone.
    public init?(zoneOffset seconds: Int) {
        guard Self.zoneOffsets.contains(Int64(seconds)) else { return nil }
        self.seconds = Int64(seconds)
    }

    // Decimal seconds with an optional minus sign and one optional line end, no more than a 32-bit clock holds.
    public init?(_ data: Data) {
        var digits = data[...]
        if digits.last == UInt8(ascii: "\n") {
            digits = digits.dropLast()
        }
        let isNegative = digits.first == UInt8(ascii: "-")
        if isNegative {
            digits = digits.dropFirst()
        }
        guard (1...10).contains(digits.count),
            digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
        else { return nil }
        let magnitude = digits.reduce(Int64(0)) { $0 * 10 + Int64($1 - UInt8(ascii: "0")) }
        guard magnitude <= Int64(UInt32.max) else { return nil }
        seconds = isNegative ? -magnitude : magnitude
    }

    public var encoded: Data {
        Data("\(seconds)\n".utf8)
    }
}
