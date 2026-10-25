import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import SystemConfiguration

// The Mac's name servers from the system configuration store (`State:/Network/Global/DNS`, as `scutil --dns` shows
// them), its routes from the routing socket (route(4)), and the firewall's state from socketfilterfw(8) (ADR-0078).
public struct SystemHostNetwork: HostNetwork {
    public static let firewall = URL(filePath: "/usr/libexec/ApplicationFirewall/socketfilterfw")

    private let firewallTool: URL
    private let firewallArguments: [String]
    private let firewallLimit: Duration

    public init() {
        self.init(firewallTool: Self.firewall, arguments: ["--getglobalstate", "--getstealthmode"])
    }

    init(firewallTool: URL, arguments: [String], limit: Duration = .seconds(2)) {
        self.firewallTool = firewallTool
        firewallArguments = arguments
        firewallLimit = limit
    }

    public func nameservers() -> [IPv4Address] {
        guard let store = SCDynamicStoreCreate(nil, "com.osmates.OSMates" as CFString, nil, nil),
            let value = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
            let servers = value[kSCPropNetDNSServerAddresses as String] as? [String]
        else { return [] }
        return Self.reachableFromGuests(servers.compactMap(IPv4Address.init))
    }

    // The host's own loopback and link-local addresses, which a guest cannot reach through NAT, are left out.
    static func reachableFromGuests(_ servers: [IPv4Address]) -> [IPv4Address] {
        servers.filter { address in
            let octets = address.octets
            return octets[0] != 127 && octets[0] != 0 && !(octets[0] == 169 && octets[1] == 254)
        }
    }

    // An RTM_GET for the destination, which sends nothing toward it; nil when there is no route or the lookup fails.
    public func route(toward destination: IPv4Address) -> HostRoute? {
        guard let interface = Self.interface(toward: destination) else { return nil }
        return HostRoute(interface: interface, isTunnel: Self.isPointToPoint(interface))
    }

    public func firewallState() async -> [String] {
        let (tool, arguments, limit) = (firewallTool, firewallArguments, firewallLimit)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.run(tool, arguments, within: limit))
            }
        }
    }

    // MARK: - The routing socket

    private static func interface(toward destination: IPv4Address) -> String? {
        let socket = Darwin.socket(PF_ROUTE, SOCK_RAW, AF_INET)
        guard socket >= 0 else { return nil }
        defer { close(socket) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let headerSize = MemoryLayout<rt_msghdr>.size
        let addressSize = MemoryLayout<sockaddr_in>.size
        let linkSize = MemoryLayout<sockaddr_dl>.size
        var request = [UInt8](repeating: 0, count: headerSize + addressSize + linkSize)
        let sequence = Int32.random(in: 1...Int32.max)
        let process = getpid()
        request.withUnsafeMutableBytes { bytes in
            var header = rt_msghdr()
            header.rtm_msglen = UInt16(bytes.count)
            header.rtm_version = UInt8(RTM_VERSION)
            header.rtm_type = UInt8(RTM_GET)
            header.rtm_addrs = RTA_DST | RTA_IFP
            header.rtm_pid = process
            header.rtm_seq = sequence
            bytes.storeBytes(of: header, as: rt_msghdr.self)
            var address = sockaddr_in()
            address.sin_len = UInt8(addressSize)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr = in_addr(s_addr: destination.value.bigEndian)
            bytes.storeBytes(of: address, toByteOffset: headerSize, as: sockaddr_in.self)
            var link = sockaddr_dl()
            link.sdl_len = UInt8(linkSize)
            link.sdl_family = sa_family_t(AF_LINK)
            bytes.storeBytes(of: link, toByteOffset: headerSize + addressSize, as: sockaddr_dl.self)
        }
        guard request.withUnsafeBytes({ write(socket, $0.baseAddress, $0.count) }) == request.count else { return nil }

        var reply = [UInt8](repeating: 0, count: 2048)
        while true {
            let count = reply.withUnsafeMutableBytes { read(socket, $0.baseAddress, $0.count) }
            guard count >= headerSize else { return nil }
            let header = reply.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
            guard header.rtm_pid == process, header.rtm_seq == sequence else { continue }
            guard header.rtm_errno == 0, header.rtm_type == UInt8(RTM_GET) else { return nil }
            return linkName(in: reply[headerSize..<min(count, Int(header.rtm_msglen))], addresses: header.rtm_addrs)
                ?? indexName(header.rtm_index)
        }
    }

    // The addresses follow the header in the order of their bits, each padded to four bytes. A sockaddr_dl has the
    // name's length at byte 5 and the name from byte 8.
    private static func linkName(in bytes: ArraySlice<UInt8>, addresses: Int32) -> String? {
        var offset = bytes.startIndex
        for bit in 0..<RTAX_MAX where addresses & (1 << bit) != 0 {
            guard offset < bytes.endIndex else { return nil }
            let length = Int(bytes[offset])
            if 1 << bit == RTA_IFP {
                let end = min(offset + length, bytes.endIndex)
                guard length >= 8, offset + 8 <= end, bytes[offset + 1] == UInt8(AF_LINK) else { return nil }
                let nameLength = Int(bytes[offset + 5])
                guard nameLength > 0, offset + 8 + nameLength <= end else { return nil }
                return String(decoding: bytes[(offset + 8)..<(offset + 8 + nameLength)], as: UTF8.self)
            }
            offset += length == 0 ? 4 : (length + 3) & ~3
        }
        return nil
    }

    private static func indexName(_ index: UInt16) -> String? {
        guard index > 0 else { return nil }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(UInt32(index), &name) != nil else { return nil }
        return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    // A tunnel is told by its flags, not its name.
    static func isPointToPoint(_ interface: String) -> Bool {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return false }
        defer { freeifaddrs(addresses) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            if String(cString: entry.pointee.ifa_name) == interface {
                return entry.pointee.ifa_flags & UInt32(IFF_POINTOPOINT) != 0
            }
            current = entry.pointee.ifa_next
        }
        return false
    }

    // MARK: - The firewall's state

    // Its lines, trimmed, or none when it fails or does not end within the limit.
    private static func run(_ tool: URL, _ arguments: [String], within limit: Duration) -> [String] {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do {
            try process.run()
        } catch {
            return []
        }
        let (seconds, attoseconds) = limit.components
        let deadline =
            DispatchTime.now() + .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
        guard ended.wait(timeout: deadline) == .success else {
            process.terminate()
            return []
        }
        guard process.terminationStatus == 0 else { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
