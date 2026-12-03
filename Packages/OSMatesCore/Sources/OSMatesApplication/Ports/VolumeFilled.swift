import Foundation

// An adapter's write the volume had no room for; the library words it with the creation it was for (ADR-0104).
public struct VolumeFilled: Error, Hashable, Sendable, CustomStringConvertible {
    public var volume: String

    public init(volume: String) {
        self.volume = volume
    }

    public var description: String { "\(volume) is full." }
}
