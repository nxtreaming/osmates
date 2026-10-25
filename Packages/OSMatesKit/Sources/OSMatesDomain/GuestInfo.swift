import Foundation

public struct GuestInfo: Codable, Hashable, Sendable {
    public var hostname: String
    public var operatingSystem: String
    public var kernel: String
    public var addresses: [GuestAddress]
    // Where Windows mounted the share device, such as Z:\, once it has (ADR-0043).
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
