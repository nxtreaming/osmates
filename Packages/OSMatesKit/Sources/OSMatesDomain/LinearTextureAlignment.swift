import Foundation

// Metal's minimum linear texture alignment for a format of a Windows guest's surfaces. KosmicKrisp pads a linear
// image's rows to it in every process that opens a shared surface, and the guest's kernel driver pads them to
// `windowsSurfaceRows` bytes, so any other alignment skews them (ADR-0166, ADR-0193).
public struct LinearTextureAlignment: Codable, Hashable, Sendable {
    public static let windowsSurfaceRows = 16

    public var format: String
    public var bytes: Int

    public init(format: String, bytes: Int) {
        self.format = format
        self.bytes = bytes
    }

    public static func notMatchingWindowsSurfaces(_ alignments: [LinearTextureAlignment]) -> LinearTextureAlignment? {
        alignments.first { $0.bytes != windowsSurfaceRows }
    }
}
