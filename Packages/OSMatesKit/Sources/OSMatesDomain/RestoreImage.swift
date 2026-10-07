import Foundation

// A macOS restore image, as Virtualization describes it.
public struct RestoreImage: Codable, Hashable, Sendable {
    public static let catalogID = "macos"

    public var url: URL
    public var build: String
    public var version: String
    public var minimumCPUCount: Int
    public var minimumMemorySize: UInt64

    public init(url: URL, build: String, version: String, minimumCPUCount: Int, minimumMemorySize: UInt64) {
        self.url = url
        self.build = build
        self.version = version
        self.minimumCPUCount = minimumCPUCount
        self.minimumMemorySize = minimumMemorySize
    }
}
