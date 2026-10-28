import Foundation

public struct GuestInfo: Codable, Hashable, Sendable {
    // What the host keeps of the agent's answer: names cut on a character, addresses that are IP literals (ADR-0102).
    public static let maximumField = 256
    public static let maximumInterface = 64
    public static let maximumAddresses = 64

    public var hostname: String
    public var operatingSystem: String
    public var kernel: String
    public var addresses: [GuestAddress]
    // Where the guest mounted the share device: a Windows drive such as Z:\ once virtiofs.exe has (ADR-0043), the
    // mount point in Linux and macOS once the agent has (ADR-0082).
    public var sharesRoot: String?
    // The guest's clock as it answered (ADR-0078).
    public var time: Date?

    public init(
        hostname: String, operatingSystem: String, kernel: String, addresses: [GuestAddress], sharesRoot: String? = nil,
        time: Date? = nil
    ) {
        self.hostname = hostname
        self.operatingSystem = operatingSystem
        self.kernel = kernel
        self.addresses = addresses
        self.sharesRoot = sharesRoot
        self.time = time
    }
}

public struct GuestAddress: Codable, Hashable, Sendable {
    public var interface: String
    public var address: String

    public init(interface: String, address: String) {
        self.interface = interface
        self.address = address
    }
}
