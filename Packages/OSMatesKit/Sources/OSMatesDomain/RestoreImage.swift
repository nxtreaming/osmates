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

    // macOS makes the account of Virtualization's provisioning options from macOS 27 on; older guests ignore them.
    public var providesAccount: Bool {
        guard let major = version.split(separator: ".", omittingEmptySubsequences: false).first.flatMap({ Int($0) })
        else { return false }
        return major >= 27
    }
}
