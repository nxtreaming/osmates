import Foundation

// RFC 5952's form.
public struct IPv6Address: Hashable, Sendable {
    public let bytes: [UInt8]

    public static let loopback = IPv6Address(trusted: Array(repeating: 0, count: 15) + [1])

    private init(trusted bytes: [UInt8]) {
        self.bytes = bytes
    }

    public init?(bytes: [UInt8]) {
        guard bytes.count == 16 else { return nil }
        self.bytes = bytes
    }

    // Without brackets, a zone or a prefix length; Darwin's inet_pton would drop a zone, and C stops at a NUL.
    public init?(_ text: some StringProtocol) {
        var address = in6_addr()
        guard text.unicodeScalars.allSatisfy({ $0.properties.isASCIIHexDigit || $0 == ":" || $0 == "." }),
            String(text).withCString({ inet_pton(AF_INET6, $0, &address) }) == 1
        else {
            return nil
        }
        bytes = withUnsafeBytes(of: &address) { Array($0) }
    }

    public var isLoopback: Bool { self == .loopback }
    public var isUnspecified: Bool { bytes.allSatisfy { $0 == 0 } }
    public var isMulticast: Bool { bytes[0] == 0xFF }
    public var isLinkLocal: Bool { bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 }
}

extension IPv6Address: CustomStringConvertible {
    public var description: String {
        var address = in6_addr()
        withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil else { return "::" }
        return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

extension IPv6Address: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let address = IPv6Address(text) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "\"\(text)\" is not an IPv6 address")
        }
        self = address
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
