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

    // macOS makes the account of Virtualization's provisioning options from macOS 27 on, on a Mac with macOS 27 or
    // later; older guests ignore them (ADR-0080, ADR-0221).
    public func providesAccount(on host: HostMacOS) -> Bool {
        host.has(.macGuestProvisioning) && (major ?? 0) >= 27
    }

    // Installing or running macOS 27 or later needs macOS 26.6 or later on the Mac (Apple, forum thread 830118).
    public func problem(on host: HostMacOS) -> RestoreImageProblem? {
        guard let major, major >= 27, !host.has(.macOS27Guests) else { return nil }
        return .needsMacOS(MacOSFeature.macOS27Guests.minimum)
    }

    private var major: Int? {
        version.split(separator: ".", omittingEmptySubsequences: false).first.flatMap { Int($0) }
    }
}
