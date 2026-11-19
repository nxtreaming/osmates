// Evidence for ADR-0209, not product code.
import Darwin
import Foundation
import ServiceManagement
import Virtualization
import XPC
import vmnet

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

let probeMAC: [UInt8] = [0x02, 0x4f, 0x53, 0x42, 0x00, 0x01]
let spoofedMAC: [UInt8] = [0x02, 0x4f, 0x53, 0x42, 0x00, 0x02]
let guestMAC = "02:4f:53:42:00:10"
let broadcastMAC: [UInt8] = [0xff, 0xff, 0xff, 0xff, 0xff, 0xff]

// MARK: bytes

func be16(_ value: Int) -> [UInt8] { [UInt8((value >> 8) & 0xff), UInt8(value & 0xff)] }
func be32(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
}
func u16(_ bytes: [UInt8], _ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(u16(bytes, offset)) << 16 | UInt32(u16(bytes, offset + 2))
}
func slice(_ bytes: [UInt8], _ from: Int, _ count: Int) -> [UInt8] { Array(bytes[from..<(from + count)]) }
func ipText(_ address: [UInt8]) -> String { address.isEmpty ? "none" : address.map(String.init).joined(separator: ".") }

func checksum(_ bytes: [UInt8]) -> [UInt8] {
    var sum: UInt64 = 0
    var index = 0
    while index + 1 < bytes.count {
        sum += UInt64(bytes[index]) << 8 | UInt64(bytes[index + 1])
        index += 2
    }
    if index < bytes.count { sum += UInt64(bytes[index]) << 8 }
    while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
    return be16(Int(~UInt16(sum)))
}

func ipv4Packet(_ source: [UInt8], _ destination: [UInt8], _ proto: UInt8, _ payload: [UInt8], id: Int = 1) -> [UInt8] {
    var header: [UInt8] = [0x45, 0] + be16(20 + payload.count) + be16(id & 0xffff) + [0x40, 0, 64, proto, 0, 0]
    header += source + destination
    let sum = checksum(header)
    header[10] = sum[0]
    header[11] = sum[1]
    return header + payload
}

func echoMessage(id: Int, sequence: Int, size: Int? = nil) -> [UInt8] {
    let data = size.map { [UInt8](repeating: 0x42, count: $0) } ?? Array("bridged-echo".utf8)
    var message: [UInt8] = [8, 0, 0, 0] + be16(id) + be16(sequence) + data
    let sum = checksum(message)
    message[2] = sum[0]
    message[3] = sum[1]
    return message
}

func ipv4Parts(_ frame: [UInt8]) -> (proto: UInt8, source: [UInt8], destination: [UInt8], payload: Int)? {
    guard frame.count >= 34, u16(frame, 12) == 0x0800 else { return nil }
    let headerLength = Int(frame[14] & 0xf) * 4
    guard headerLength >= 20, frame.count >= 14 + headerLength else { return nil }
    return (frame[23], slice(frame, 26, 4), slice(frame, 30, 4), 14 + headerLength)
}

func hostAddress(on interface: String) -> [UInt8]? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let list else { return nil }
    defer { freeifaddrs(list) }
    var entry: UnsafeMutablePointer<ifaddrs>? = list
    while let current = entry {
        defer { entry = current.pointee.ifa_next }
        guard String(cString: current.pointee.ifa_name) == interface, let address = current.pointee.ifa_addr,
            address.pointee.sa_family == sa_family_t(AF_INET)
        else { continue }
        return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            withUnsafeBytes(of: $0.pointee.sin_addr.s_addr) { Array($0) }
        }
    }
    return nil
}

func defaultRouter() -> [UInt8]? {
    let process = Process()
    process.executableURL = URL(filePath: "/sbin/route")
    process.arguments = ["-n", "get", "default"]
    let pipe = Pipe()
    process.standardOutput = pipe
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    guard let line = text.split(separator: "\n").first(where: { $0.contains("gateway:") }),
        let value = line.split(separator: " ").last
    else { return nil }
    var address = in_addr()
    guard inet_pton(AF_INET, String(value), &address) == 1 else { return nil }
    return withUnsafeBytes(of: address.s_addr) { Array($0) }
}

// MARK: the helper

func daemonStatus() -> String {
    switch SMAppService.daemon(plistName: Names.daemonPlist).status {
    case .notRegistered: "notRegistered"
    case .enabled: "enabled"
    case .requiresApproval: "requiresApproval"
    case .notFound: "notFound"
    @unknown default: "unknown"
    }
}

final class HelperLink {
    let session: XPCSession

    init() throws {
        session = try XPCSession(
            machService: Names.helper, requirement: .isFromSameTeam(andMatchesSigningIdentifier: Names.helper))
    }

    deinit {
        session.cancel(reason: "The probe is done.")
    }

    func send(_ fields: [String: String], extra: (inout XPCDictionary) -> Void = { _ in }) throws -> XPCDictionary {
        var message = XPCDictionary()
        for (key, value) in fields { message[key] = value }
        extra(&message)
        return try session.sendSync(message: message)
    }

    enum Opened: Equatable {
        case socket(Int32, maximumPacket: Int)
        case refused(String)
    }

    func open(_ interface: String, mac: String) throws -> Opened {
        let reply = try send([Key.operation: "open", Key.interface: interface, Key.mac: mac])
        let report: String? = reply[Key.report]
        if let report { say("helper: \(report)") }
        if let refused: String = reply[Key.refused] { return .refused(refused) }
        guard let object: xpc_object_t = reply[Key.socket], xpc_get_type(object) == XPC_TYPE_FD else {
            return .refused("no socket in the reply")
        }
        let descriptor = xpc_fd_dup(object)
        var status = stat()
        guard descriptor >= 0, fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else {
            if descriptor >= 0 { close(descriptor) }
            return .refused("the reply's descriptor is not a socket")
        }
        setFrameBuffers(descriptor)
        let mtu: Int64? = reply[Key.mtu]
        let maximum: Int64? = reply[Key.maximumPacket]
        say("helper: socket \(descriptor), mtu \(mtu ?? 0), max packet \(maximum ?? 0)")
        return .socket(descriptor, maximumPacket: Int(maximum ?? 0))
    }

    func stats() -> String {
        guard let reply = try? send([Key.operation: "stats"]) else { return "no stats" }
        let keys = [
            Key.toNetwork, Key.toGuest, Key.lostToGuest, Key.droppedSource, Key.droppedSize, Key.notForGuest,
        ]
        return keys.map { key -> String in
            let value: Int64? = reply[key]
            return "\(key) \(value.map(String.init) ?? "none")"
        }.joined(separator: ", ")
    }
}

// MARK: a client on the socket

struct Lease {
    var address: [UInt8] = []
    var mask: [UInt8] = []
    var router: [UInt8] = []
    var dns: [[UInt8]] = []
    var server: [UInt8] = []
    var seconds: UInt32 = 0

    var text: String {
        "address \(ipText(address)) mask \(ipText(mask)) router \(ipText(router)) DNS "
            + "\(dns.isEmpty ? "none" : dns.map(ipText).joined(separator: ",")) server \(ipText(server)) lease \(seconds) s"
    }
}

final class SocketClient: @unchecked Sendable {
    let socket: Int32
    let mac: [UInt8]
    private let condition = NSCondition()
    private var inbox: [[UInt8]] = []
    private var count = 0
    private var stopped = false
    private var nextID = 0
    var lease = Lease()

    init(socket: Int32, mac: [UInt8]) {
        self.socket = socket
        self.mac = mac
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let received = recv(socket, &buffer, buffer.count, 0)
                if received <= 0 {
                    if received < 0, errno == EINTR { continue }
                    if condition.withLock({ stopped }) || received < 0 { return }
                    continue
                }
                if count < 12 {
                    let frame = Array(buffer[0..<received])
                    let type = received >= 14 ? String(format: "%04x", u16(frame, 12)) : "short"
                    say(
                        "from the network: \(received) bytes, \(macText(slice(frame, 6, 6))) to \(macText(slice(frame, 0, 6))), type \(type)"
                    )
                }
                condition.withLock {
                    inbox.append(Array(buffer[0..<received]))
                    if inbox.count > 4096 { inbox.removeFirst(2048) }
                    count += 1
                    condition.broadcast()
                }
            }
        }
    }

    var received: Int { condition.withLock { count } }

    func stop() {
        condition.withLock { stopped = true }
        shutdown(socket, SHUT_RDWR)
        close(socket)
    }

    @discardableResult
    func send(_ frame: [UInt8]) -> Bool {
        Darwin.send(socket, frame, frame.count, 0) == frame.count
    }

    func wait(_ seconds: Double, _ match: ([UInt8]) -> Bool) -> [UInt8]? {
        let end = Date().addingTimeInterval(seconds)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let index = inbox.firstIndex(where: match) { return inbox.remove(at: index) }
            if !condition.wait(until: end) { return inbox.firstIndex(where: match).map { inbox.remove(at: $0) } }
        }
    }

    private func newID() -> Int {
        nextID += 1
        return 0x4200 | nextID
    }

    private func dhcpFrame(type: UInt8, xid: UInt32, client: [UInt8] = [0, 0, 0, 0], options: [UInt8] = []) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 236)
        message[0] = 1
        message[1] = 1
        message[2] = 6
        message.replaceSubrange(4..<8, with: be32(xid))
        // Broadcast replies: the client has no address yet, and a Wi-Fi bridge may not pass a unicast one.
        message[10] = 0x80
        message.replaceSubrange(12..<16, with: client)
        message.replaceSubrange(28..<34, with: mac)
        message += [99, 130, 83, 99, 53, 1, type] + options + [55, 4, 1, 3, 6, 51, 255]
        while message.count < 300 { message.append(0) }
        let udp = be16(68) + be16(67) + be16(8 + message.count) + [0, 0] + message
        let destination: [UInt8] = type == 7 ? lease.server : [255, 255, 255, 255]
        let to = type == 7 ? (resolve(lease.server) ?? broadcastMAC) : broadcastMAC
        return to + mac + be16(0x0800) + ipv4Packet(client, destination, 17, udp)
    }

    private func dhcpReply(_ frame: [UInt8], xid: UInt32) -> (type: Int, lease: Lease)? {
        guard let parts = ipv4Parts(frame), parts.proto == 17, frame.count >= parts.payload + 8 + 240 else {
            return nil
        }
        let bootp = parts.payload + 8
        guard u16(frame, parts.payload) == 67, u16(frame, parts.payload + 2) == 68, frame[bootp] == 2,
            u32(frame, bootp + 4) == xid, slice(frame, bootp + 28, 6) == mac
        else { return nil }
        var lease = Lease(address: slice(frame, bootp + 16, 4))
        var type = 0
        var index = bootp + 240
        while index + 1 < frame.count, frame[index] != 255 {
            if frame[index] == 0 {
                index += 1
                continue
            }
            let length = Int(frame[index + 1])
            guard index + 2 + length <= frame.count else { break }
            let value = slice(frame, index + 2, length)
            switch frame[index] {
            case 53: type = Int(value.first ?? 0)
            case 1: lease.mask = value
            case 3: lease.router = Array(value.prefix(4))
            case 6: lease.dns = stride(from: 0, to: length - 3, by: 4).map { Array(value[$0..<($0 + 4)]) }
            case 54: lease.server = value
            case 51 where length == 4: lease.seconds = u32(value, 0)
            default: break
            }
            index += 2 + length
        }
        return (type, lease)
    }

    // A DISCOVER every 3 s for 15 s, as a guest's client sends them while a bridge's port comes up.
    func dhcp() -> Bool {
        let start = Date()
        let xid = UInt32.random(in: 1...UInt32.max)
        var offerFrame: [UInt8]?
        for _ in 0..<5 where offerFrame == nil {
            send(dhcpFrame(type: 1, xid: xid))
            offerFrame = wait(3) { self.dhcpReply($0, xid: xid)?.type == 2 }
        }
        guard let offerFrame, let offer = dhcpReply(offerFrame, xid: xid) else {
            say("DHCP: no offer within 15 s")
            return false
        }
        say("DHCP: offer of \(ipText(offer.lease.address)) after \(milliseconds(since: start))")
        send(dhcpFrame(type: 3, xid: xid, options: [50, 4] + offer.lease.address + [54, 4] + offer.lease.server))
        guard let ackFrame = wait(10, { [5, 6].contains(self.dhcpReply($0, xid: xid)?.type ?? 0) }),
            let ack = dhcpReply(ackFrame, xid: xid), ack.type == 5
        else {
            say("DHCP: no ACK within 10 s")
            return false
        }
        lease = ack.lease
        say("DHCP: lease after \(milliseconds(since: start)): \(lease.text)")
        return true
    }

    func release() {
        guard !lease.address.isEmpty, !lease.server.isEmpty else { return }
        send(
            dhcpFrame(
                type: 7, xid: UInt32.random(in: 1...UInt32.max), client: lease.address, options: [54, 4] + lease.server)
        )
        say("DHCP: released \(ipText(lease.address))")
    }

    func arpRequest(for target: [UInt8], from source: [UInt8], as sender: [UInt8]? = nil) -> [UInt8] {
        let senderMAC = sender ?? mac
        return broadcastMAC + senderMAC + be16(0x0806) + [0, 1, 8, 0, 6, 4, 0, 1] + senderMAC + source
            + [0, 0, 0, 0, 0, 0] + target
    }

    func resolve(_ target: [UInt8]) -> [UInt8]? {
        for _ in 0..<3 {
            send(arpRequest(for: target, from: lease.address))
            if let reply = wait(
                1, { $0.count >= 42 && u16($0, 12) == 0x0806 && u16($0, 20) == 2 && slice($0, 28, 4) == target })
            {
                return slice(reply, 22, 6)
            }
        }
        return nil
    }

    func echo(_ destination: [UInt8], at nextHop: [UInt8], size: Int? = nil) -> Int {
        var replies = 0
        let id = newID()
        for sequence in 1...3 {
            let start = Date()
            let message = echoMessage(id: id, sequence: sequence, size: size)
            send(nextHop + mac + be16(0x0800) + ipv4Packet(lease.address, destination, 1, message, id: id + sequence))
            let reply = wait(2) { frame in
                guard let parts = ipv4Parts(frame), parts.proto == 1, parts.source == destination,
                    parts.destination == self.lease.address, frame.count >= parts.payload + 8
                else { return false }
                return frame[parts.payload] == 0 && u16(frame, parts.payload + 4) == id
                    && u16(frame, parts.payload + 6) == sequence
            }
            if reply != nil {
                replies += 1
                say("echo \(sequence) from \(ipText(destination)) after \(milliseconds(since: start))")
            }
        }
        return replies
    }
}

final class DirectBridge {
    let guestEnd: Int32
    private let relayEnd: Int32
    private let port: VmnetPort
    private let pump: FramePump
    let mac: [UInt8]
    private let dropped = Dropped()
    private var stopped = false

    private init(guestEnd: Int32, relayEnd: Int32, port: VmnetPort, mac: [UInt8]) {
        self.guestEnd = guestEnd
        self.relayEnd = relayEnd
        self.port = port
        self.mac = mac
        pump = bridgedPump(socket: relayEnd, port: port, mac: mac, dropped: dropped, clamp: true)
        pump.start()
    }

    static func open(_ interface: String, mac: [UInt8], allocate: Bool = false) -> DirectBridge? {
        guard bridgeableInterfaces().contains(interface) else {
            say("result: \(interface) is not among vmnet's bridgeable interfaces \(bridgeableInterfaces())")
            return nil
        }
        let (port, report) = startBridged(interface, allocate: allocate)
        say("bridged on \(interface) in this process: \(report)")
        guard let port else { return nil }
        guard let (relayEnd, guestEnd) = frameSocketPair() else {
            say("result: socketpair: errno \(errno)")
            _ = port.stop()
            return nil
        }
        let chosen = allocate ? (port.assignedMAC ?? mac) : mac
        return DirectBridge(guestEnd: guestEnd, relayEnd: relayEnd, port: port, mac: chosen)
    }

    var stats: String { "\(pump.counts), \(dropped.text)" }

    // The guest's end is its owner's to close.
    func stop() -> String {
        guard !stopped else { return "already stopped" }
        stopped = true
        pump.stop()
        close(relayEnd)
        return "relay \(stats); interface stop: \(port.stop())"
    }

    deinit {
        _ = stop()
    }
}

// MARK: rows

func framesRow(_ interface: String, throughHelper: Bool, allocate: Bool) {
    let way = throughHelper ? "through the helper (\(daemonStatus()))" : "in this process"
    say("frames on \(interface) \(way); the Mac's address \(hostAddress(on: interface).map(ipText) ?? "none")")
    let socket: Int32
    var mac = probeMAC
    var link: HelperLink?
    var bridge: DirectBridge?
    if throughHelper {
        do {
            let opened = try HelperLink()
            link = opened
            switch try opened.open(interface, mac: macText(probeMAC)) {
            case .socket(let descriptor, _): socket = descriptor
            case .refused(let refusal):
                say("result: refused: \(refusal)")
                return
            }
        } catch {
            say("result: no session: \(error)")
            return
        }
    } else {
        guard let opened = DirectBridge.open(interface, mac: probeMAC, allocate: allocate) else { return }
        bridge = opened
        socket = opened.guestEnd
        mac = opened.mac
    }
    say("the client's MAC: \(macText(mac))")
    let client = SocketClient(socket: socket, mac: mac)
    defer {
        client.stop()
        if let link { say("helper stats: \(link.stats())") }
        if let bridge { say("stop: \(bridge.stop())") }
    }
    // ARP probes (RFC 5227) from 0.0.0.0: an answer shows the path both ways before any lease.
    for (name, address) in [("this Mac", hostAddress(on: interface)), ("the default router", defaultRouter())] {
        guard let address else { continue }
        client.send(client.arpRequest(for: address, from: [0, 0, 0, 0]))
        let answer = client.wait(2) {
            $0.count >= 42 && u16($0, 12) == 0x0806 && u16($0, 20) == 2 && slice($0, 28, 4) == address
        }
        say(
            "result: ARP probe for \(name) \(ipText(address)): \(answer.map { "answered from \(macText(slice($0, 22, 6)))" } ?? "no answer in 2 s")"
        )
    }
    guard client.dhcp() else {
        say("result: no lease; frames from the network: \(client.received)")
        return
    }
    if let router = client.lease.router.isEmpty ? nil : client.lease.router {
        if let routerMAC = client.resolve(router) {
            say(
                "result: router \(ipText(router)) at \(macText(routerMAC)), echo \(client.echo(router, at: routerMAC))/3"
            )
            for frame in [1506, 1514] {
                say(
                    "result: router, echo in \(frame)-byte frames \(client.echo(router, at: routerMAC, size: frame - 42))/3"
                )
            }
        } else {
            say("result: router \(ipText(router)) did not answer ARP")
        }
    }
    if let mac = hostAddress(on: interface) {
        if let macHardware = client.resolve(mac) {
            say(
                "result: this Mac's \(ipText(mac)) at \(macText(macHardware)), echo \(client.echo(mac, at: macHardware))/3"
            )
        } else {
            say("result: this Mac's \(ipText(mac)) did not answer ARP")
        }
    }
    for _ in 0..<10 {
        client.send(client.arpRequest(for: client.lease.router, from: client.lease.address, as: spoofedMAC))
    }
    say("sent 10 ARP requests from \(macText(spoofedMAC)), which the relay must drop")
    usleep(200_000)
    client.release()
    usleep(200_000)
    say("result: frames from the network \(client.received)")
}

func refusalsRow(_ interface: String) {
    let good = macText(probeMAC)
    let requests: [(String, [String: String], (inout XPCDictionary) -> Void, String)] = [
        ("loopback", [Key.operation: "open", Key.interface: "lo0", Key.mac: good], { _ in }, "interfaceNotBridgeable"),
        (
            "multicast MAC", [Key.operation: "open", Key.interface: interface, Key.mac: "03:4f:53:42:00:01"], { _ in },
            "macMulticast"
        ),
        (
            "a vendor's MAC", [Key.operation: "open", Key.interface: interface, Key.mac: "00:1c:42:00:00:01"], { _ in },
            "macNotLocallyAdministered"
        ),
        (
            "a mode key", [Key.operation: "open", Key.interface: interface, Key.mac: good, "mode": "shared"], { _ in },
            "unexpectedKey"
        ),
        ("another operation", [Key.operation: "route"], { _ in }, "unknownOperation"),
        ("a number", [Key.operation: "open", Key.interface: interface], { $0[Key.mac] = Int64(1) }, "notAString"),
    ]
    var unexpected = 0
    for (label, fields, extra, expected) in requests {
        do {
            let link = try HelperLink()
            let reply = try link.send(fields, extra: extra)
            let refused: String? = reply[Key.refused]
            if refused != expected { unexpected += 1 }
            say("\(label): \(refused ?? "accepted")\(refused == expected ? "" : ", expected \(expected)")")
        } catch {
            unexpected += 1
            say("\(label): no reply: \(error)")
        }
    }
    do {
        let first = try HelperLink()
        let second = try HelperLink()
        let opened = try first.open(interface, mac: good)
        say("first session, open: \(opened)")
        let again = try first.open(interface, mac: macText(spoofedMAC))
        say("first session, open again: \(again)")
        let taken = try second.open(interface, mac: good)
        say("second session, the first's MAC: \(taken)")
        let other = try second.open(interface, mac: macText(spoofedMAC))
        say("second session, another MAC: \(other)")
        if case .socket(let descriptor, _) = opened { close(descriptor) } else { unexpected += 1 }
        if again != .refused(Refusal.alreadyOpen.rawValue) { unexpected += 1 }
        if taken != .refused(Refusal.macInUse.rawValue) { unexpected += 1 }
        if case .socket(let descriptor, _) = other { close(descriptor) } else { unexpected += 1 }
    } catch {
        unexpected += 1
        say("sessions: \(error)")
    }
    say("result: \(unexpected) unexpected")
}

// MARK: a guest

// The worker's side of the helper's socket, where the MSS clamp runs.
final class ClampRelay: @unchecked Sendable {
    let guestEnd: Int32
    private let relayEnd: Int32
    private let helperEnd: Int32
    private let maximumPacket: Int
    private let lock = NSLock()
    private var stopping = false
    private var clamped = 0
    private let ended = DispatchGroup()

    init?(helperSocket: Int32, maximumPacket: Int) {
        guard let (relayEnd, guestEnd) = frameSocketPair() else { return nil }
        self.relayEnd = relayEnd
        self.guestEnd = guestEnd
        helperEnd = helperSocket
        self.maximumPacket = maximumPacket
        for (from, to) in [(relayEnd, helperSocket), (helperSocket, relayEnd)] {
            wakeReceives(from)
            ended.enter()
            Thread.detachNewThread { [self] in
                Thread.current.qualityOfService = .userInitiated
                move(from: from, to: to)
                ended.leave()
            }
        }
    }

    private var isStopping: Bool { lock.withLock { stopping } }

    private func move(from: Int32, to: Int32) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65536, alignment: 16)
        defer { buffer.deallocate() }
        while !isStopping {
            let received = recv(from, buffer.baseAddress, buffer.count, 0)
            guard received > 0 else {
                if received < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR { return }
                continue
            }
            let frame = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<received])
            if clampMSS(frame, maximumPacket: maximumPacket) { lock.withLock { clamped += 1 } }
            _ = sendFrame(to, UnsafeRawBufferPointer(frame)) { isStopping }
        }
    }

    // The guest's end is its owner's to close.
    func stop() -> String {
        let first = lock.withLock {
            defer { stopping = true }
            return !stopping
        }
        guard first else { return "already stopped" }
        ended.wait()
        close(relayEnd)
        close(helperEnd)
        return "clamped \(lock.withLock { clamped })"
    }
}

enum Row: String {
    case nat
    case natRelay = "nat-relay"
    case bridged
    case bridgedHelper = "bridged-helper"
}

final class RowNetwork {
    var attachment: VZNetworkDeviceAttachment
    private var network: vmnet_network_ref?
    private var stopRelay: (() -> Void)?
    var helper: HelperLink?

    private init(attachment: VZNetworkDeviceAttachment) {
        self.attachment = attachment
    }

    deinit {
        stopRelay?()
        if let network { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(network)).release() }
    }

    static func make(_ row: Row, interface: String) -> RowNetwork? {
        switch row {
        case .nat, .natRelay:
            var status = vmnet_return_t.VMNET_SUCCESS
            guard let configuration = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status) else {
                say("result: no configuration: \(statusName(status))")
                return nil
            }
            defer { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(configuration)).release() }
            guard let network = vmnet_network_create(configuration, &status) else {
                say("result: no shared network: \(statusName(status))")
                return nil
            }
            if row == .nat {
                let made = RowNetwork(attachment: VZVmnetNetworkDeviceAttachment(network: network))
                made.network = network
                return made
            }
            let (port, report) = VmnetPort.start("relay", limit: 8) { queue, handler in
                let description = xpc_dictionary_create(nil, nil, 0)
                xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, false)
                return vmnet_interface_start_with_network(network, description, queue, handler)
            }
            say("relay interface: \(report)")
            guard let port, let (relayEnd, guestEnd) = frameSocketPair() else { return nil }
            let pump = FramePump(socket: relayEnd, port: port, toNetwork: { _ in true }, toGuest: { _ in true })
            pump.start()
            let attachment = VZFileHandleNetworkDeviceAttachment(
                fileHandle: FileHandle(fileDescriptor: guestEnd, closeOnDealloc: true))
            attachment.maximumTransmissionUnit = 1500
            let made = RowNetwork(attachment: attachment)
            made.network = network
            made.stopRelay = {
                pump.stop()
                close(relayEnd)
                say("relay counts: \(pump.counts); interface stop: \(port.stop())")
            }
            return made
        case .bridged:
            guard let mac = parseMAC(guestMAC), let bridge = DirectBridge.open(interface, mac: mac) else { return nil }
            let attachment = VZFileHandleNetworkDeviceAttachment(
                fileHandle: FileHandle(fileDescriptor: bridge.guestEnd, closeOnDealloc: true))
            attachment.maximumTransmissionUnit = 1500
            let made = RowNetwork(attachment: attachment)
            made.stopRelay = { say("stop: \(bridge.stop())") }
            return made
        case .bridgedHelper:
            do {
                let helper = try HelperLink()
                switch try helper.open(interface, mac: guestMAC) {
                case .socket(let descriptor, let maximumPacket):
                    guard let relay = ClampRelay(helperSocket: descriptor, maximumPacket: maximumPacket) else {
                        close(descriptor)
                        say("result: socketpair: errno \(errno)")
                        return nil
                    }
                    let attachment = VZFileHandleNetworkDeviceAttachment(
                        fileHandle: FileHandle(fileDescriptor: relay.guestEnd, closeOnDealloc: true))
                    attachment.maximumTransmissionUnit = 1500
                    let made = RowNetwork(attachment: attachment)
                    made.helper = helper
                    made.stopRelay = { say("worker side: \(relay.stop())") }
                    return made
                case .refused(let refusal):
                    say("result: refused: \(refusal)")
                    return nil
                }
            } catch {
                say("result: no session: \(error)")
                return nil
            }
        }
    }
}

@MainActor
func guestRow(_ row: Row, disk: URL, seed: URL, work: URL, interface: String, limit: Double) async {
    say("guest row \(row.rawValue) on \(interface); helper \(daemonStatus())")
    guard let network = RowNetwork.make(row, interface: interface) else { return }
    let console = work.appending(path: "console.log")
    FileManager.default.createFile(atPath: console.path, contents: nil)
    let configuration = VZVirtualMachineConfiguration()
    do {
        let platform = VZGenericPlatformConfiguration()
        let store = try VZEFIVariableStore(
            creatingVariableStoreAt: work.appending(path: "efi-variables.bin"), options: [.allowOverwrite])
        let boot = VZEFIBootLoader()
        boot.variableStore = store
        configuration.platform = platform
        configuration.bootLoader = boot
        configuration.cpuCount = 2
        configuration.memorySize = 2 << 30
        let root = try VZDiskImageStorageDeviceAttachment(
            url: disk, readOnly: false, cachingMode: .automatic, synchronizationMode: .full)
        let seedDisk = try VZDiskImageStorageDeviceAttachment(url: seed, readOnly: true)
        configuration.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: root), VZVirtioBlockDeviceConfiguration(attachment: seedDisk),
        ]
        let device = VZVirtioNetworkDeviceConfiguration()
        guard let mac = VZMACAddress(string: guestMAC) else { return }
        device.macAddress = mac
        device.attachment = network.attachment
        configuration.networkDevices = [device]
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: console))
        configuration.serialPorts = [serial]
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        try configuration.validate()
    } catch {
        say("result: configuration refused: \(error)")
        return
    }
    let machine = VZVirtualMachine(configuration: configuration)
    let start = Date()
    do {
        try await machine.start()
    } catch {
        say("result: start failed: \(error)")
        return
    }
    say("guest started")
    var printed = 0
    while Date().timeIntervalSince(start) < limit {
        try? await Task.sleep(for: .seconds(1))
        let lines = ((try? String(contentsOf: console, encoding: .utf8)) ?? "")
            .replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
            .filter { $0.contains("OSMATES-PROBE") }
        for line in lines.dropFirst(printed) { say("guest: \(line.trimmingCharacters(in: .whitespaces).prefix(300))") }
        printed = max(printed, lines.count)
        if lines.contains(where: { $0.contains("OSMATES-PROBE done") }) { break }
        if machine.state == .stopped || machine.state == .error { break }
    }
    if Date().timeIntervalSince(start) >= limit { say("result: no done line within \(Int(limit)) s") }
    if let helper = network.helper { say("helper stats: \(helper.stats())") }
    if machine.canRequestStop { try? machine.requestStop() }
    for _ in 0..<20 where machine.state != .stopped { try? await Task.sleep(for: .seconds(1)) }
    if machine.canStop { try? await machine.stop() }
    say("guest row \(row.rawValue) done after \(milliseconds(since: start))")
    withExtendedLifetime(network) {}
}

// MARK: main

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "status":
    say("helper \(daemonStatus())")
case "register":
    do {
        try SMAppService.daemon(plistName: Names.daemonPlist).register()
    } catch {
        say("register: \(error)")
    }
    say("helper \(daemonStatus())")
    if daemonStatus() == "requiresApproval" {
        say("approve BridgedProbe in System Settings > General > Login Items & Extensions")
        SMAppService.openSystemSettingsLoginItems()
    }
case "unregister":
    do {
        try SMAppService.daemon(plistName: Names.daemonPlist).unregister()
    } catch {
        say("unregister: \(error)")
    }
    say("helper \(daemonStatus())")
case "try" where arguments.count >= 2 && isInterfaceName(arguments[1]):
    tryBridged(arguments[1], options: arguments.dropFirst(2))
case "frames" where arguments.count >= 2 && isInterfaceName(arguments[1]):
    framesRow(
        arguments[1], throughHelper: arguments.dropFirst(2).contains("--helper"),
        allocate: arguments.dropFirst(2).contains("--allocate"))
case "refusals" where arguments.count == 2 && isInterfaceName(arguments[1]):
    refusalsRow(arguments[1])
case "guest" where arguments.count >= 6 && isInterfaceName(arguments[5]):
    guard let row = Row(rawValue: arguments[1]) else {
        print("rows: nat, nat-relay, bridged, bridged-helper")
        exit(2)
    }
    let limit = Double(arguments.count > 6 ? arguments[6] : "900") ?? 900
    let work = URL(filePath: arguments[4])
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    await guestRow(
        row, disk: URL(filePath: arguments[2]), seed: URL(filePath: arguments[3]), work: work,
        interface: arguments[5], limit: limit)
default:
    print(
        """
        usage: bridged-probe try <interface> [--allocate] [--offloads] [--mode bridged|host|shared] [--unlisted]
               | frames <interface> [--helper | --allocate] | status | register | unregister | refusals <interface>
               | guest nat|nat-relay|bridged|bridged-helper <disk> <seed> <work dir> <interface> [seconds]
        """)
    exit(2)
}
exit(0)
