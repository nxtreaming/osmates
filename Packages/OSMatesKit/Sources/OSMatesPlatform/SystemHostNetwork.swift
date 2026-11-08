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
        guard let interface = RoutingSocket.get(.ipv4(destination))?.interface else { return nil }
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
