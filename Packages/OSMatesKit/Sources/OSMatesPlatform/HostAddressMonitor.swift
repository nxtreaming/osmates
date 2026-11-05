import Darwin
import Foundation
import OSMatesDomain
import Synchronization
import SystemConfiguration

// getifaddrs failed, with its errno: a read that fails is never an empty list (ADR-0153 point 7).
public struct HostAddressReadError: Error, Hashable, Sendable, CustomStringConvertible {
    public var code: Int32
    public var meaning: String

    public init(code: Int32) {
        self.code = code
        meaning = String(cString: strerror(code))
    }

    public var description: String { "getifaddrs failed: \(meaning) (errno \(code))" }
}

// Reads the Mac's addresses before each link, then on configd notices and every 10 s (ADR-0153 point 7).
public final class HostAddressMonitor: Sendable {
    // One getifaddrs entry as the kernel gives it.
    public struct Entry: Hashable, Sendable {
        public var interface: String
        public var flags: Int32
        // 4 or 16 bytes.
        public var address: [UInt8]
        public var prefixLength: Int
        // ifa_broadaddr of an IPv4 address.
        public var broadcast: [UInt8]?

        public init(interface: String, flags: Int32, address: [UInt8], prefixLength: Int, broadcast: [UInt8]? = nil) {
            self.interface = interface
            self.flags = flags
            self.address = address
            self.prefixLength = prefixLength
            self.broadcast = broadcast
        }
    }

    public typealias Reader = @Sendable () throws(HostAddressReadError) -> [Entry]

    private struct Watch: @unchecked Sendable {
        var store: SCDynamicStore?
        var timer: DispatchSourceTimer
    }

    private struct State: Sendable {
        var sequence: UInt64 = 0
        var last: [HostInterfaceRange]?
        var failing = false
        var handler: (@Sendable (HostAddressRead) -> Void)?
        var watch: Watch?
    }

    static let notificationKey = "State:/Network/Interface/[^/]+/IPv[46]"

    private let reader: Reader
    private let retryWait: Duration
    private let interval: DispatchTimeInterval
    private let log: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "com.osmates.host-addresses")
    private let state = Mutex(State())

    public convenience init(log: @escaping @Sendable (String) -> Void) {
        self.init(reader: Self.getifaddrsEntries, log: log)
    }

    init(
        reader: @escaping Reader, retryWait: Duration = .milliseconds(100),
        interval: DispatchTimeInterval = .seconds(10),
        log: @escaping @Sendable (String) -> Void
    ) {
        self.reader = reader
        self.retryWait = retryWait
        self.interval = interval
        self.log = log
    }

    public func read() throws(HostAddressReadError) -> [HostInterfaceRange] {
        try reader().compactMap(Self.range)
    }

    // Up to three reads, 100 ms apart; the last one's error.
    public func snapshot() throws(HostAddressReadError) -> HostAddressRead {
        var failure = HostAddressReadError(code: EIO)
        for attempt in 0..<3 {
            if attempt > 0 {
                let (seconds, attoseconds) = retryWait.components
                Thread.sleep(forTimeInterval: Double(seconds) + Double(attoseconds) / 1e18)
            }
            do {
                return try state.withLock { state throws(HostAddressReadError) -> HostAddressRead in
                    let list = try read()
                    state.sequence += 1
                    state.last = list
                    return HostAddressRead(sequence: state.sequence, interfaces: list)
                }
            } catch {
                failure = error
            }
        }
        throw failure
    }

    // A second start while one runs changes nothing.
    public func start(_ handler: @escaping @Sendable (HostAddressRead) -> Void) {
        let started = state.withLock { state -> Bool in
            guard state.watch == nil else { return false }
            state.handler = handler
            let timer = DispatchSource.makeTimerSource(queue: queue)
            state.watch = Watch(store: nil, timer: timer)
            return true
        }
        guard started else { return }
        let store = makeStore()
        if store == nil {
            log("The Mac's addresses are read every 10 seconds only: configd's notices could not be set up")
        }
        let timer = state.withLock { state -> DispatchSourceTimer? in
            state.watch?.store = store
            return state.watch?.timer
        }
        // configd may not publish every address an interface gains, as an alias on lo0.
        timer?.schedule(deadline: .now() + interval, repeating: interval)
        timer?.setEventHandler { [weak self] in self?.refresh() }
        timer?.resume()
    }

    // Returns once the queue ran what it had.
    public func stop() {
        let watch = state.withLock { state -> Watch? in
            defer {
                state.watch = nil
                state.handler = nil
            }
            return state.watch
        }
        guard let watch else { return }
        if let store = watch.store { SCDynamicStoreSetDispatchQueue(store, nil) }
        watch.timer.cancel()
        queue.sync {}
    }

    // A failure keeps the last list and is logged at the start and end of a streak.
    func refresh() {
        let (handler, changed): ((@Sendable (HostAddressRead) -> Void)?, HostAddressRead?) = state.withLock { state in
            let result = Result { () throws(HostAddressReadError) in try read() }
            switch result {
            case .success(let list):
                state.sequence += 1
                if state.failing {
                    state.failing = false
                    log("The Mac's addresses are read again")
                }
                guard list != state.last else { return (nil, nil) }
                state.last = list
                return (state.handler, HostAddressRead(sequence: state.sequence, interfaces: list))
            case .failure(let error):
                if !state.failing {
                    state.failing = true
                    log("The Mac's addresses could not be read; the filter keeps the last ones: \(error)")
                }
                return (nil, nil)
            }
        }
        if let handler, let changed { handler(changed) }
    }

    private func makeStore() -> SCDynamicStore? {
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil,
            copyDescription: nil)
        guard
            let store = SCDynamicStoreCreate(
                nil, "com.osmates.host-addresses" as CFString,
                { _, _, info in
                    guard let info else { return }
                    Unmanaged<HostAddressMonitor>.fromOpaque(info).takeUnretainedValue().refresh()
                }, &context),
            SCDynamicStoreSetNotificationKeys(store, nil, [Self.notificationKey] as CFArray),
            SCDynamicStoreSetDispatchQueue(store, queue)
        else { return nil }
        return store
    }

    // An IPv6 link-local address with its zone in bytes 2 and 3 gets them cleared, as Apple's ifconfig does.
    static func range(_ entry: Entry) -> HostInterfaceRange? {
        let address: IPAddress
        switch entry.address.count {
        case 4:
            address = .ipv4(IPv4Address(entry.address.reduce(0) { $0 << 8 | UInt32($1) }))
        case 16:
            var bytes = entry.address
            if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 {
                bytes[2] = 0
                bytes[3] = 0
            }
            guard let ipv6 = IPv6Address(bytes: bytes) else { return nil }
            address = .ipv6(ipv6)
        default:
            return nil
        }
        let pointToPoint = entry.flags & IFF_POINTOPOINT != 0
        var broadcast: IPv4Address?
        if entry.flags & IFF_BROADCAST != 0, !pointToPoint, let bytes = entry.broadcast, bytes.count == 4 {
            broadcast = IPv4Address(bytes.reduce(0) { $0 << 8 | UInt32($1) })
        }
        return HostInterfaceRange(
            interface: entry.interface, address: address, prefixLength: entry.prefixLength,
            isLoopback: entry.flags & IFF_LOOPBACK != 0, isPointToPoint: pointToPoint, broadcast: broadcast)
    }

    static let getifaddrsEntries: Reader = { () throws(HostAddressReadError) -> [Entry] in
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { throw HostAddressReadError(code: errno) }
        defer { freeifaddrs(list) }
        var entries: [Entry] = []
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap(\.self) {
            guard let socket = entry.pointee.ifa_addr, let mask = entry.pointee.ifa_netmask,
                let address = bytes(socket), let prefixLength = prefixLength(mask, family: socket.pointee.sa_family)
            else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            let broadcast = address.count == 4 ? entry.pointee.ifa_dstaddr.flatMap { bytes($0) } : nil
            entries.append(
                Entry(
                    interface: String(cString: entry.pointee.ifa_name), flags: flags, address: address,
                    prefixLength: prefixLength, broadcast: broadcast))
        }
        return entries
    }

    private static func bytes(_ socket: UnsafePointer<sockaddr>) -> [UInt8]? {
        switch Int32(socket.pointee.sa_family) {
        case AF_INET:
            var address = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return withUnsafeBytes(of: &address) { Array($0) }
        case AF_INET6:
            var address = socket.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: &address) { Array($0) }
        default:
            return nil
        }
    }

    private static func prefixLength(_ mask: UnsafePointer<sockaddr>, family: sa_family_t) -> Int? {
        switch Int32(family) {
        case AF_INET:
            let value = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return UInt32(bigEndian: value).nonzeroBitCount
        case AF_INET6:
            var value = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: &value) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
        default:
            return nil
        }
    }
}
