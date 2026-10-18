import Darwin
import Foundation
import OSMatesDomain

// ssh's ProxyCommand with ProxyUseFdpass: the person's process, never osmatesd, connects to the guest (ADR-0056).
public struct SSHDialer: Sendable {
    public enum Outcome: Error, Hashable, Sendable {
        case refused
        case unreachable(String)
        case timedOut
    }

    public struct Attempt: Hashable, Sendable {
        public var address: IPv4Address
        public var outcome: Outcome

        public init(address: IPv4Address, outcome: Outcome) {
            self.address = address
            self.outcome = outcome
        }
    }

    public struct Failure: Error, Hashable, Sendable {
        public var attempts: [Attempt]

        public init(attempts: [Attempt]) {
            self.attempts = attempts
        }

        // What ssh's ProxyCommand prints. Windows' own firewall drops what its OpenSSH Server rule does not cover.
        public func reason(reaching endpoint: SSHEndpoint, port: UInt16) -> String {
            let name = endpoint.name
            if attempts.allSatisfy({ $0.outcome == .refused }) {
                return switch endpoint.system {
                case .linux: "\(name) refused ssh on port \(port): sshd does not run in the guest."
                case .macOS:
                    "\(name) refused ssh on port \(port): turn Remote Login on in the guest's System Settings > "
                        + "General > Sharing."
                case .windows: "\(name) refused ssh on port \(port): OpenSSH Server does not run in the guest."
                }
            }
            let tried = attempts.map { attempt in
                switch attempt.outcome {
                case .refused: "\(attempt.address) refused the connection"
                case .timedOut: "\(attempt.address) did not answer"
                case .unreachable(let reason): "\(attempt.address): \(reason)"
                }
            }
            let failed =
                "ssh cannot reach \(name) on port \(port) within \(SSHRoute.budget.components.seconds) seconds: "
                + tried.joined(separator: "; ") + "."
            guard endpoint.system == .windows, attempts.contains(where: { $0.outcome == .timedOut }) else {
                return failed + " A VPN or a firewall, on the Mac or in the guest, may block it."
            }
            return failed + " Windows' firewall may block it: OpenSSH Server's rule \(WindowsOpenSSH.firewallRule) "
                + "covers private networks only, and Windows counts OSMates' network as public. Let the rule cover "
                + "it with: \(WindowsOpenSSH.firewallLine(for: name)). A VPN or a firewall on the Mac may block it too."
        }
    }

    public enum DialFailure: Error, Hashable, Sendable {
        case unreachable(Failure)
        // macOS still denied the local network when the wait ended.
        case localNetworkDenied
    }

    // How long the dialer keeps trying while macOS denies the local network, and how often.
    public struct LocalNetworkWait: Hashable, Sendable {
        public var duration: Duration
        public var interval: Duration

        public init(duration: Duration = .seconds(30), interval: Duration = .seconds(1)) {
            self.duration = duration
            self.interval = interval
        }
    }

    public typealias Connect =
        @Sendable (_ address: IPv4Address, _ port: UInt16, _ timeout: Duration) -> Result<
            Int32, Outcome
        >
    public typealias LocalNetworkCheck = @Sendable (_ address: IPv4Address, _ port: UInt16) async -> Bool

    private let attempt: Connect
    private let localNetworkDenied: LocalNetworkCheck

    public init(
        connect: @escaping Connect = SSHDialer.connectSocket,
        localNetworkDenied: @escaping LocalNetworkCheck = { await SSHDialer.localNetworkDenied($0, port: $1) }
    ) {
        attempt = connect
        self.localNetworkDenied = localNetworkDenied
    }

    // The first candidate that answers. While macOS denies the local network, `denied` runs once and the dialer
    // tries again until the wait ends: macOS may show its alert only to a process that is still running (TN3179).
    public func dial(
        _ candidates: [IPv4Address], port: UInt16, waiting wait: LocalNetworkWait = LocalNetworkWait(),
        denied: () -> Void
    ) async throws(DialFailure) -> Int32 {
        let deadline = ContinuousClock.now + wait.duration
        var told = false
        while true {
            let failure: Failure
            do throws(Failure) {
                return try connect(to: candidates, port: port)
            } catch {
                failure = error
            }
            guard let first = candidates.first, await localNetworkDenied(first, port) else {
                throw .unreachable(failure)
            }
            if !told {
                denied()
                told = true
            }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { throw .localNetworkDenied }
            try? await Task.sleep(for: wait.interval)
        }
    }

    // The first address that answers, trying at most `attempts` in all within `budget`. Each gets an even share of what
    // remains, so an address that does not answer leaves time for the next.
    public func connect(
        to addresses: [IPv4Address], port: UInt16, budget: Duration = SSHRoute.budget,
        attempts: Int = SSHRoute.maximumAttempts
    ) throws(Failure) -> Int32 {
        let deadline = ContinuousClock.now + budget
        let tried = Array(addresses.prefix(attempts))
        var failures: [Attempt] = []
        for (index, address) in tried.enumerated() {
            let left = deadline - ContinuousClock.now
            guard left > .zero else {
                failures.append(Attempt(address: address, outcome: .timedOut))
                continue
            }
            switch attempt(address, port, left / (tried.count - index)) {
            case .success(let descriptor): return descriptor
            case .failure(let outcome): failures.append(Attempt(address: address, outcome: outcome))
            }
        }
        throw Failure(attempts: failures)
    }

    // A blocking socket, connected within `timeout`.
    public static func connectSocket(_ address: IPv4Address, port: UInt16, timeout: Duration) -> Result<Int32, Outcome>
    {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .failure(outcome(of: errno)) }
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        target.sin_addr.s_addr = address.value.bigEndian
        let started = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if started != 0 {
            guard errno == EINPROGRESS else { return failing(descriptor, outcome(of: errno)) }
            let deadline = ContinuousClock.now + timeout
            var ready: Int32 = 0
            repeat {
                let left = max(deadline - ContinuousClock.now, .zero)
                let milliseconds = Int32(clamping: Int64((left / .milliseconds(1)).rounded(.up)))
                var entry = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                ready = poll(&entry, 1, milliseconds)
            } while ready < 0 && errno == EINTR && ContinuousClock.now < deadline
            guard ready > 0 else { return failing(descriptor, ready == 0 ? .timedOut : outcome(of: errno)) }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else {
                return failing(descriptor, outcome(of: errno))
            }
            guard error == 0 else { return failing(descriptor, outcome(of: error)) }
        }
        _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK)
        return .success(descriptor)
    }

    private static func failing(_ descriptor: Int32, _ outcome: Outcome) -> Result<Int32, Outcome> {
        close(descriptor)
        return .failure(outcome)
    }

    private static func outcome(of error: Int32) -> Outcome {
        switch error {
        case ECONNREFUSED: .refused
        case ETIMEDOUT: .timedOut
        default: .unreachable(String(cString: strerror(error)))
        }
    }

    // One zero byte with the descriptor in an SCM_RIGHTS message, as OpenSSH's mm_send_fd sends it.
    public static func send(_ descriptor: Int32, over socket: Int32) throws(Outcome) {
        let header = Self.aligned(MemoryLayout<cmsghdr>.size)
        let space = header + Self.aligned(MemoryLayout<Int32>.size)
        var control = [UInt8](repeating: 0, count: space)
        var byte: UInt8 = 0
        let sent = control.withUnsafeMutableBytes { control in
            withUnsafeMutableBytes(of: &byte) { byte in
                guard let base = control.baseAddress else { return -1 }
                base.storeBytes(
                    of: cmsghdr(
                        cmsg_len: socklen_t(header + MemoryLayout<Int32>.size), cmsg_level: SOL_SOCKET,
                        cmsg_type: SCM_RIGHTS),
                    as: cmsghdr.self)
                (base + header).storeBytes(of: descriptor, as: Int32.self)
                var vector = iovec(iov_base: byte.baseAddress, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { vector in
                    var message = msghdr(
                        msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1, msg_control: base,
                        msg_controllen: socklen_t(space), msg_flags: 0)
                    var result: Int
                    repeat {
                        result = sendmsg(socket, &message, 0)
                    } while result < 0 && errno == EINTR
                    return result
                }
            }
        }
        guard sent == 1 else { throw .unreachable(String(cString: strerror(errno))) }
    }

    // CMSG_ALIGN of <sys/socket.h>: to 4 bytes.
    private static func aligned(_ size: Int) -> Int {
        (size + 3) & ~3
    }

    public static func macNetworks() -> (subnets: [IPv4Subnet], addresses: [IPv4Address]) {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return ([], []) }
        defer { freeifaddrs(first) }
        var subnets: [IPv4Subnet] = []
        var addresses: [IPv4Address] = []
        var current = first
        while let entry = current {
            current = entry.pointee.ifa_next
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = entry.pointee.ifa_addr,
                address.pointee.sa_family == sa_family_t(AF_INET), let netmask = entry.pointee.ifa_netmask,
                let prefix = prefixLength(of: ipv4(netmask)), prefix > 0
            else { continue }
            let host = ipv4(address)
            addresses.append(host)
            let subnet = IPv4Subnet(
                address: IPv4Address(host.value & IPv4Address.mask(prefixLength: prefix).value), prefixLength: prefix)
            if !subnets.contains(subnet) { subnets.append(subnet) }
        }
        return (subnets, addresses)
    }

    private static func ipv4(_ address: UnsafeMutablePointer<sockaddr>) -> IPv4Address {
        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            IPv4Address(UInt32(bigEndian: $0.pointee.sin_addr.s_addr))
        }
    }

    // Nil for a mask whose ones do not all lead.
    static func prefixLength(of mask: IPv4Address) -> Int? {
        let inverted = ~mask.value
        return inverted & (inverted &+ 1) == 0 ? mask.value.nonzeroBitCount : nil
    }
}
