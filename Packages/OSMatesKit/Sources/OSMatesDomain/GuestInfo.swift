import Foundation

public struct GuestInfo: Codable, Hashable, Sendable {
    public var hostname: String
    public var operatingSystem: String
    public var kernel: String
    public var addresses: [GuestAddress]
    public var agentVersion: String

    public init(
        hostname: String, operatingSystem: String, kernel: String, addresses: [GuestAddress], agentVersion: String
    ) {
        self.hostname = hostname
        self.operatingSystem = operatingSystem
        self.kernel = kernel
        self.addresses = addresses
        self.agentVersion = agentVersion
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
