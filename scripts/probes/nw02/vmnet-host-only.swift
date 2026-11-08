// Host-only network probe: host-mode vmnet networks for library machines (ADR-0148). Evidence, not product code.
//
// No guest: `vmnet-host-only --vmnet <row>` makes vmnet networks and puts DHCP clients of its own on them, each an
// interface without offloads that answers ARP and ICMP echo for its address.
//   host        a host-mode network: two clients' leases and options, client to client, client to the Mac's address,
//               the Mac's ping to a client, 20 echoes to 1.1.1.1 around the Mac's IP forwarding count, DNS over UDP
//               and TCP to the server DHCP names, and the bridge's ifconfig
//   host-nodns  the same on a network made with vmnet_network_configuration_disable_dns_proxy
//   static      on a default host and a default shared network, a client with a lease and one with an address it chose
//   two-host    two host-mode networks, a client on each, echo from one to the other through its gateway, both ways
//   host-shared a host-mode and a shared network, the same
//   two-shared  two shared networks, the same
//   handoff     a host-mode network rebuilt from its serialization in the same process, a client on each
//   subnet      host and shared mode on three ranges, alone and with a reservation for the client
// One guest: `vmnet-host-only <test guest> <work dir> peer|outside` boots the test guest on
// VZVmnetNetworkDeviceAttachment over a host-mode network beside a client of its own and a listener on the Mac's
// address on that network.
//
// Every vmnet call has a 10 s limit and prints its status and time; the load average comes first.
import Darwin
import Foundation
import Virtualization
import vmnet

setvbuf(stdout, nil, _IOLBF, 0)

let stampFormat: DateFormatter = {
    let format = DateFormatter()
    format.dateFormat = "HH:mm:ss.SSS"
    return format
}()
let sayLock = NSLock()
func say(_ text: String) {
    sayLock.lock()
    print("[\(stampFormat.string(from: Date()))] \(text)")
    sayLock.unlock()
}

func milliseconds(since start: Date) -> String { String(format: "%.0f ms", Date().timeIntervalSince(start) * 1000) }

func loadAverage() -> String {
    var load = [Double](repeating: 0, count: 3)
    getloadavg(&load, 3)
    return load.map { String(format: "%.2f", $0) }.joined(separator: " ")
}

final class Box<Value>: @unchecked Sendable {
    var value: Value?
}

// Runs `body` on a thread of its own and waits at most 10 s for it.
func limited<Value>(_ label: String, _ body: @escaping () -> Value) -> Value? {
    let start = Date()
    let box = Box<Value>()
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        box.value = body()
        done.signal()
    }
    guard done.wait(timeout: .now() + 10) == .success else {
        say("\(label): no answer in 10 s")
        return nil
    }
    say("\(label): answered in \(milliseconds(since: start))")
    return box.value
}

// MARK: bytes

func be16(_ value: Int) -> [UInt8] { [UInt8((value >> 8) & 0xff), UInt8(value & 0xff)] }
func be32(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
}
func u16(_ bytes: [UInt8], _ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 { UInt32(u16(bytes, offset)) << 16 | UInt32(u16(bytes, offset + 2)) }
func sum16(_ bytes: [UInt8], _ initial: UInt32 = 0) -> UInt32 {
    var sum = UInt64(initial)
    var index = 0
    while index + 1 < bytes.count {
        sum += UInt64(bytes[index]) << 8 | UInt64(bytes[index + 1])
        index += 2
    }
    if index < bytes.count { sum += UInt64(bytes[index]) << 8 }
    while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
    return UInt32(sum)
}
func checksum(_ bytes: [UInt8], _ initial: UInt32 = 0) -> [UInt8] {
    var sum = sum16(bytes, initial)
    while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
    return be16(Int(~UInt16(sum)))
}
func ipText(_ address: [UInt8]) -> String { address.isEmpty ? "none" : address.map(String.init).joined(separator: ".") }
func ipBytes(_ text: String) -> [UInt8] {
    var address = in_addr()
    guard inet_pton(AF_INET, text, &address) == 1 else { fatalError("\(text) is not an IPv4 address") }
    return withUnsafeBytes(of: address.s_addr) { Array($0) }
}
func macText(_ address: [UInt8]) -> String { address.map { String(format: "%02x", $0) }.joined(separator: ":") }
func slice(_ bytes: [UInt8], _ from: Int, _ count: Int) -> [UInt8] { Array(bytes[from..<(from + count)]) }

let broadcastMAC: [UInt8] = [0xff, 0xff, 0xff, 0xff, 0xff, 0xff]

func ipv4Packet(_ source: [UInt8], _ destination: [UInt8], _ proto: UInt8, _ payload: [UInt8], id: Int = 1) -> [UInt8] {
    var header: [UInt8] = [0x45, 0] + be16(20 + payload.count) + be16(id & 0xffff) + [0x40, 0, 64, proto, 0, 0]
    header += source + destination
    let sum = checksum(header)
    header[10] = sum[0]
    header[11] = sum[1]
    return header + payload
}

func echoMessage(type: UInt8, id: Int, sequence: Int, data: [UInt8] = Array("nw02-echo".utf8)) -> [UInt8] {
    var message: [UInt8] = [type, 0, 0, 0] + be16(id) + be16(sequence) + data
    let sum = checksum(message)
    message[2] = sum[0]
    message[3] = sum[1]
    return message
}

func tcpSegment(_ source: [UInt8], _ destination: [UInt8], sourcePort: Int, port: Int, sequence: UInt32, flags: UInt8)
    -> [UInt8]
{
    var segment = be16(sourcePort) + be16(port) + be32(sequence) + be32(0) + [0x50, flags] + be16(65535) + [0, 0, 0, 0]
    let sum = checksum(segment, sum16(source + destination, 6 + UInt32(segment.count)))
    segment[16] = sum[0]
    segment[17] = sum[1]
    return segment
}

func dnsQuery(_ name: String, id: Int) -> [UInt8] {
    var query = be16(id) + [0x01, 0x00] + be16(1) + be16(0) + be16(0) + be16(0)
    for label in name.split(separator: ".") { query += [UInt8(label.utf8.count)] + Array(label.utf8) }
    return query + [0] + be16(1) + be16(1)
}

// The IPv4 parts of a frame: protocol, source, destination and where its payload starts.
func ipv4Parts(_ frame: [UInt8]) -> (proto: UInt8, source: [UInt8], destination: [UInt8], payload: Int)? {
    guard frame.count >= 34, u16(frame, 12) == 0x0800 else { return nil }
    let headerLength = Int(frame[14] & 0xf) * 4
    guard headerLength >= 20, frame.count >= 14 + headerLength else { return nil }
    return (frame[23], slice(frame, 26, 4), slice(frame, 30, 4), 14 + headerLength)
}

// MARK: process output

func run(_ path: String, _ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(filePath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return "\(path) did not start: \(error)" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

func macPing(_ address: [UInt8]) -> String {
    let output = run("/sbin/ping", ["-c", "3", "-W", "1000", "-t", "6", ipText(address)])
    return output.split(separator: "\n").first { $0.contains("packets transmitted") }.map(String.init) ?? output
}

func ipForwarding() -> String {
    "net.inet.ip.forwarding=" + run("/usr/sbin/sysctl", ["-n", "net.inet.ip.forwarding"])
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func forwardedCount() -> String {
    run("/usr/sbin/netstat", ["-s", "-p", "ip"]).split(separator: "\n").filter { $0.contains("forward") }
        .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "; ")
}

// The Mac's interface that holds `address`, from getifaddrs.
func interface(holding address: [UInt8]) -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
        guard let socket = entry.pointee.ifa_addr, Int32(socket.pointee.sa_family) == AF_INET else { continue }
        let held = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            withUnsafeBytes(of: $0.pointee.sin_addr.s_addr) { Array($0) }
        }
        if held == address { return String(cString: entry.pointee.ifa_name) }
    }
    return nil
}

func showBridge(holding address: [UInt8]) {
    guard let name = interface(holding: address) else {
        say("the Mac holds \(ipText(address)) on no interface")
        return
    }
    let lines = run("/sbin/ifconfig", [name]).split(separator: "\n")
        .filter { $0.contains("inet") || $0.contains("mtu") || $0.contains("member") || $0.contains("status") }
        .map { $0.trimmingCharacters(in: .whitespaces) }
    say("ifconfig \(name): \(lines.joined(separator: " | "))")
}

// MARK: vmnet

final class Net: @unchecked Sendable {
    let label: String
    let ref: vmnet_network_ref
    private var released = false

    init(label: String, ref: vmnet_network_ref) {
        self.label = label
        self.ref = ref
    }

    struct Reservation {
        var mac: [UInt8]
        var address: [UInt8]
    }

    static func make(
        _ label: String, mode: vmnet_mode_t, subnet: (address: String, mask: String)? = nil,
        reservation: Reservation? = nil, withoutDNSProxy: Bool = false
    ) -> Net? {
        let modeName = mode == .VMNET_HOST_MODE ? "host" : "shared"
        let made: (OpaquePointer?, String)? = limited("\(label) vmnet_network_configuration_create(\(modeName))") {
            var status = vmnet_return_t.VMNET_SUCCESS
            guard let configuration = vmnet_network_configuration_create(mode, &status) else {
                return (nil, "status \(status.rawValue)")
            }
            return (configuration, "status \(status.rawValue)")
        }
        guard let made, let configuration = made.0 else {
            say("\(label): no configuration (\(made?.1 ?? "no answer"))")
            return nil
        }
        say("\(label): configuration \(made.1)")
        defer { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(configuration)).release() }
        if withoutDNSProxy {
            _ = limited("\(label) vmnet_network_configuration_disable_dns_proxy") {
                vmnet_network_configuration_disable_dns_proxy(configuration)
            }
        }
        if let subnet {
            var address = in_addr()
            var mask = in_addr()
            inet_pton(AF_INET, subnet.address, &address)
            inet_pton(AF_INET, subnet.mask, &mask)
            let status = limited("\(label) vmnet_network_configuration_set_ipv4_subnet(\(subnet.address) \(subnet.mask))") {
                vmnet_network_configuration_set_ipv4_subnet(configuration, &address, &mask).rawValue
            }
            say("\(label): set_ipv4_subnet status \(status.map(String.init) ?? "none")")
        }
        if let reservation {
            var client = ether_addr_t(
                octet: (
                    reservation.mac[0], reservation.mac[1], reservation.mac[2], reservation.mac[3], reservation.mac[4],
                    reservation.mac[5]
                ))
            var address = in_addr()
            inet_pton(AF_INET, ipText(reservation.address), &address)
            let status = limited("\(label) vmnet_network_configuration_add_dhcp_reservation") {
                vmnet_network_configuration_add_dhcp_reservation(configuration, &client, &address).rawValue
            }
            say(
                "\(label): add_dhcp_reservation \(macText(reservation.mac)) -> \(ipText(reservation.address)) status "
                    + "\(status.map(String.init) ?? "none")")
        }
        let network: (OpaquePointer?, UInt32)? = limited("\(label) vmnet_network_create") {
            var status = vmnet_return_t.VMNET_SUCCESS
            let network = vmnet_network_create(configuration, &status)
            return (network, status.rawValue)
        }
        guard let network, let ref = network.0 else {
            say("\(label): vmnet_network_create failed with \(network.map { String($0.1) } ?? "no answer")")
            return nil
        }
        let net = Net(label: label, ref: ref)
        say("\(label): network \(modeName), status \(network.1), \(net.subnetText)")
        return net
    }

    static func rebuilt(_ label: String, from other: Net) -> Net? {
        let serialization: xpc_object_t?? = limited("\(label) vmnet_network_copy_serialization") {
            var status = vmnet_return_t.VMNET_SUCCESS
            let object = vmnet_network_copy_serialization(other.ref, &status)
            say("\(label): copy_serialization status \(status.rawValue)")
            return object
        }
        guard let serialization = serialization ?? nil else { return nil }
        let rebuilt: (OpaquePointer?, UInt32)? = limited("\(label) vmnet_network_create_with_serialization") {
            var status = vmnet_return_t.VMNET_SUCCESS
            let network = vmnet_network_create_with_serialization(serialization, &status)
            return (network, status.rawValue)
        }
        guard let rebuilt, let ref = rebuilt.0 else {
            say("\(label): create_with_serialization failed with \(rebuilt.map { String($0.1) } ?? "no answer")")
            return nil
        }
        let net = Net(label: label, ref: ref)
        say("\(label): rebuilt, status \(rebuilt.1), \(net.subnetText)")
        return net
    }

    var subnet: (address: [UInt8], mask: [UInt8]) {
        var address = in_addr()
        var mask = in_addr()
        vmnet_network_get_ipv4_subnet(ref, &address, &mask)
        return (withUnsafeBytes(of: address.s_addr) { Array($0) }, withUnsafeBytes(of: mask.s_addr) { Array($0) })
    }

    // The Mac's address on the network: the subnet's second address. vmnet reports a default network's subnet by
    // that address (192.168.128.1), an explicit one as it was set, so the network's address is masked first.
    var hostAddress: [UInt8] {
        let (address, mask) = subnet
        let network = zip(address, mask).map { $0 & $1 }
        return [network[0], network[1], network[2], network[3] + 1]
    }

    var subnetText: String { "subnet \(ipText(subnet.address)) mask \(ipText(subnet.mask))" }

    func release() {
        guard !released else { return }
        released = true
        Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(ref)).release()
    }
}

final class Iface: @unchecked Sendable {
    let ref: interface_ref
    let maxPacket: Int
    let readMax: Int
    let queue: DispatchQueue

    private init(ref: interface_ref, maxPacket: Int, readMax: Int, queue: DispatchQueue) {
        self.ref = ref
        self.maxPacket = maxPacket
        self.readMax = readMax
        self.queue = queue
    }

    // Without offloads and without a MAC address from vmnet, as the engine's link starts its interface.
    static func start(_ label: String, on net: Net) -> Iface? {
        let description = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, false)
        let queue = DispatchQueue(label: "nw02.\(label)", qos: .userInitiated)
        let done = DispatchSemaphore(value: 0)
        let answer = Box<(UInt32, Int, Int)>()
        let start = Date()
        let ref = vmnet_interface_start_with_network(net.ref, description, queue) { status, parameters in
            var maxPacket = 1514
            var readMax = 1
            if let parameters {
                maxPacket = Int(xpc_dictionary_get_uint64(parameters, vmnet_max_packet_size_key))
                readMax = max(Int(xpc_dictionary_get_uint64(parameters, vmnet_read_max_packets_key)), 1)
            }
            answer.value = (status.rawValue, maxPacket, readMax)
            done.signal()
        }
        guard let ref else {
            say("\(label): vmnet_interface_start_with_network returned no interface")
            return nil
        }
        guard done.wait(timeout: .now() + 10) == .success, let (status, maxPacket, readMax) = answer.value else {
            say("\(label): vmnet_interface_start_with_network: no answer in 10 s")
            return nil
        }
        say("\(label): vmnet_interface_start_with_network status \(status) in \(milliseconds(since: start))")
        guard status == vmnet_return_t.VMNET_SUCCESS.rawValue else { return nil }
        return Iface(ref: ref, maxPacket: max(maxPacket, 1514), readMax: readMax, queue: queue)
    }

    func stop(_ label: String) {
        vmnet_interface_set_event_callback(ref, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
        let done = DispatchSemaphore(value: 0)
        let start = Date()
        guard vmnet_stop_interface(ref, DispatchQueue.global(), { _ in done.signal() }) == .VMNET_SUCCESS else {
            say("\(label): vmnet_stop_interface refused")
            return
        }
        if done.wait(timeout: .now() + 10) == .timedOut {
            say("\(label): vmnet_stop_interface: no answer in 10 s")
        } else {
            say("\(label): stopped in \(milliseconds(since: start))")
        }
    }

    func write(_ frame: [UInt8]) {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: max(frame.count, 1), alignment: 16)
        defer { buffer.deallocate() }
        frame.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: frame.count) }
        var vector = iovec(iov_base: buffer, iov_len: frame.count)
        withUnsafeMutablePointer(to: &vector) { vector in
            var packet = vmpktdesc(vm_pkt_size: frame.count, vm_pkt_iov: vector, vm_pkt_iovcnt: 1, vm_flags: 0)
            var count: Int32 = 1
            _ = vmnet_write(ref, &packet, &count)
        }
    }

    func read() -> [[UInt8]] {
        let buffers = (0..<readMax).map { _ in UnsafeMutableRawPointer.allocate(byteCount: maxPacket, alignment: 16) }
        defer { buffers.forEach { $0.deallocate() } }
        let vectors = UnsafeMutablePointer<iovec>.allocate(capacity: readMax)
        let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: readMax)
        defer {
            vectors.deallocate()
            packets.deallocate()
        }
        for index in 0..<readMax {
            vectors[index] = iovec(iov_base: buffers[index], iov_len: maxPacket)
            packets[index] = vmpktdesc(
                vm_pkt_size: maxPacket, vm_pkt_iov: vectors + index, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var count = Int32(readMax)
        guard vmnet_read(ref, packets, &count) == .VMNET_SUCCESS else { return [] }
        return (0..<Int(count)).map {
            Array(UnsafeRawBufferPointer(start: buffers[$0], count: packets[$0].vm_pkt_size))
        }
    }
}

// MARK: a client of the probe's own

struct Lease {
    var address: [UInt8] = []
    var mask: [UInt8] = []
    var router: [UInt8] = []
    var dns: [[UInt8]] = []
    var server: [UInt8] = []
    var seconds: UInt32 = 0
    var serverMAC: [UInt8] = []

    var text: String {
        "address \(ipText(address)) mask \(ipText(mask)) router \(router.isEmpty ? "none (no option 3)" : ipText(router)) "
            + "DNS \(dns.isEmpty ? "none (no option 6)" : dns.map(ipText).joined(separator: ",")) server "
            + "\(ipText(server)) at \(macText(serverMAC)) lease \(seconds) s"
    }
}

// An interface with a MAC address of its own that answers ARP and ICMP echo for its address once it has one.
final class Client: @unchecked Sendable {
    let name: String
    let iface: Iface
    let mac: [UInt8]
    private let condition = NSCondition()
    private var inbox: [[UInt8]] = []
    private var heldAddress: [UInt8] = []
    private var answered = 0
    var lease = Lease()
    private var nextID = 0

    var address: [UInt8] {
        get { condition.withLock { heldAddress } }
        set { condition.withLock { heldAddress = newValue } }
    }

    var echoesAnswered: Int { condition.withLock { answered } }

    init(name: String, iface: Iface, macLast: UInt8) {
        self.name = name
        self.iface = iface
        mac = [0x02, 0x4e, 0x57, 0x02, 0x00, macLast]
        vmnet_interface_set_event_callback(iface.ref, .VMNET_INTERFACE_PACKETS_AVAILABLE, iface.queue) {
            [weak self] _, _ in
            self?.drain()
        }
    }

    static func on(_ net: Net, name: String, macLast: UInt8) -> Client? {
        Iface.start(name, on: net).map { Client(name: name, iface: $0, macLast: macLast) }
    }

    func stop() { iface.stop(name) }

    private func drain() {
        while true {
            let frames = iface.read()
            if frames.isEmpty { return }
            frames.forEach(handle)
        }
    }

    private func handle(_ frame: [UInt8]) {
        let own = address
        if !own.isEmpty, frame.count >= 42, u16(frame, 12) == 0x0806, u16(frame, 20) == 1, slice(frame, 38, 4) == own {
            let reply = [0, 1, 8, 0, 6, 4, 0, 2] + mac + own + slice(frame, 22, 6) + slice(frame, 28, 4)
            iface.write(slice(frame, 22, 6) + mac + be16(0x0806) + reply)
        }
        if !own.isEmpty, let parts = ipv4Parts(frame), parts.proto == 1, parts.destination == own,
            frame.count >= parts.payload + 8, frame[parts.payload] == 8
        {
            let request = Array(frame[parts.payload...].prefix(u16(frame, 16) - (parts.payload - 14)))
            let reply = echoMessage(
                type: 0, id: u16(request, 4), sequence: u16(request, 6), data: Array(request.dropFirst(8)))
            iface.write(slice(frame, 6, 6) + mac + be16(0x0800) + ipv4Packet(own, parts.source, 1, reply))
            condition.withLock { answered += 1 }
        }
        condition.lock()
        inbox.append(frame)
        if inbox.count > 4096 { inbox.removeFirst(2048) }
        condition.broadcast()
        condition.unlock()
    }

    func wait(_ seconds: Double, _ match: ([UInt8]) -> Bool) -> [UInt8]? {
        let end = Date().addingTimeInterval(seconds)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let index = inbox.firstIndex(where: match) { return inbox.remove(at: index) }
            if !condition.wait(until: end) {
                return inbox.firstIndex(where: match).map { inbox.remove(at: $0) }
            }
        }
    }

    func send(to destination: [UInt8], type: Int, _ payload: [UInt8]) {
        iface.write(destination + mac + be16(type) + payload)
    }

    private func newID() -> Int {
        nextID += 1
        return Int(mac[5]) << 8 | nextID
    }

    // MARK: DHCP

    private func dhcpFrame(type: UInt8, xid: UInt32, request: [UInt8]? = nil, server: [UInt8]? = nil) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 236)
        message[0] = 1
        message[1] = 1
        message[2] = 6
        message.replaceSubrange(4..<8, with: be32(xid))
        message[10] = 0x80
        message.replaceSubrange(28..<34, with: mac)
        message += [99, 130, 83, 99, 53, 1, type]
        if let request { message += [50, 4] + request }
        if let server { message += [54, 4] + server }
        message += [55, 6, 1, 3, 6, 15, 51, 54, 255]
        while message.count < 300 { message.append(0) }
        let udp = be16(68) + be16(67) + be16(8 + message.count) + [0, 0] + message
        return broadcastMAC + mac + be16(0x0800) + ipv4Packet([0, 0, 0, 0], [255, 255, 255, 255], 17, udp)
    }

    private func dhcpReply(_ frame: [UInt8], xid: UInt32) -> (type: Int, lease: Lease)? {
        guard let parts = ipv4Parts(frame), parts.proto == 17, frame.count >= parts.payload + 8 + 240 else { return nil }
        let bootp = parts.payload + 8
        guard u16(frame, parts.payload) == 67, u16(frame, parts.payload + 2) == 68, frame[bootp] == 2,
            u32(frame, bootp + 4) == xid, slice(frame, bootp + 28, 6) == mac
        else { return nil }
        var lease = Lease(address: slice(frame, bootp + 16, 4), serverMAC: slice(frame, 6, 6))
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

    @discardableResult
    func dhcp() -> Bool {
        let start = Date()
        let xid = UInt32.random(in: 1...UInt32.max)
        iface.write(dhcpFrame(type: 1, xid: xid))
        guard let offerFrame = wait(5, { self.dhcpReply($0, xid: xid)?.type == 2 }),
            let offer = dhcpReply(offerFrame, xid: xid)
        else {
            say("\(name): no DHCP offer in 5 s")
            return false
        }
        say("\(name): offer \(ipText(offer.lease.address)) after \(milliseconds(since: start))")
        iface.write(dhcpFrame(type: 3, xid: xid, request: offer.lease.address, server: offer.lease.server))
        guard let ackFrame = wait(5, { [5, 6].contains(self.dhcpReply($0, xid: xid)?.type ?? 0) }),
            let ack = dhcpReply(ackFrame, xid: xid)
        else {
            say("\(name): no DHCP ack in 5 s")
            return false
        }
        guard ack.type == 5 else {
            say("\(name): DHCP NAK")
            return false
        }
        lease = ack.lease
        address = ack.lease.address
        say("\(name): lease after \(milliseconds(since: start)): \(lease.text)")
        return true
    }

    // MARK: ARP, echo, DNS and TCP

    // The MAC address that answers ARP for `target`, asked from `source` (the client's address by default).
    func resolve(_ target: [UInt8], from source: [UInt8]? = nil) -> [UInt8]? {
        let sender = source ?? address
        let request = [0, 1, 8, 0, 6, 4, 0, 1] + mac + sender + [0, 0, 0, 0, 0, 0] + target
        for _ in 0..<3 {
            send(to: broadcastMAC, type: 0x0806, request)
            if let reply = wait(1, { $0.count >= 42 && u16($0, 12) == 0x0806 && u16($0, 20) == 2 && slice($0, 28, 4) == target })
            {
                return slice(reply, 22, 6)
            }
        }
        return nil
    }

    // How many of `count` echoes to `destination` through `nextHop` came back, each within 2 s.
    func echo(_ destination: [UInt8], through nextHop: [UInt8], count: Int = 3, from source: [UInt8]? = nil) -> Int {
        let sender = source ?? address
        var replies = 0
        let id = newID()
        for sequence in 1...count {
            let message = echoMessage(type: 8, id: id, sequence: sequence)
            send(to: nextHop, type: 0x0800, ipv4Packet(sender, destination, 1, message, id: id + sequence))
            let reply = wait(2) { frame in
                guard let parts = ipv4Parts(frame), parts.proto == 1, parts.source == destination,
                    parts.destination == sender, frame.count >= parts.payload + 8
                else { return false }
                return frame[parts.payload] == 0 && u16(frame, parts.payload + 4) == id
                    && u16(frame, parts.payload + 6) == sequence
            }
            if reply != nil { replies += 1 }
        }
        return replies
    }

    // An ICMP destination unreachable that quotes a packet to `destination`.
    private func unreachable(_ frame: [UInt8], to destination: [UInt8], proto: UInt8) -> Int? {
        guard let parts = ipv4Parts(frame), parts.proto == 1, frame.count >= parts.payload + 8 + 20,
            frame[parts.payload] == 3
        else { return nil }
        let quoted = parts.payload + 8
        guard frame[quoted + 9] == proto, slice(frame, quoted + 16, 4) == destination else { return nil }
        return Int(frame[parts.payload + 1])
    }

    func dnsOverUDP(_ server: [UInt8], through nextHop: [UInt8], name lookup: String) -> String {
        let id = newID()
        let query = dnsQuery(lookup, id: id)
        let sourcePort = 40000 + id % 20000
        let udp = be16(sourcePort) + be16(53) + be16(8 + query.count) + [0, 0] + query
        let start = Date()
        send(to: nextHop, type: 0x0800, ipv4Packet(address, server, 17, udp, id: id))
        let reply = wait(5) { frame in
            guard let parts = ipv4Parts(frame) else { return false }
            if parts.proto == 17, parts.source == server, frame.count >= parts.payload + 8 + 12,
                u16(frame, parts.payload) == 53, u16(frame, parts.payload + 2) == sourcePort
            {
                return true
            }
            return self.unreachable(frame, to: server, proto: 17) != nil
        }
        guard let reply, let parts = ipv4Parts(reply) else { return "silence for 5 s" }
        if parts.proto == 1 {
            return "ICMP unreachable code \(unreachable(reply, to: server, proto: 17) ?? -1) after \(milliseconds(since: start))"
        }
        let dns = parts.payload + 8
        let flags = u16(reply, dns + 2)
        return "answer rcode \(flags & 0xf), \(u16(reply, dns + 6)) records, after \(milliseconds(since: start))"
    }

    func tcpOpen(_ destination: [UInt8], port: Int, through nextHop: [UInt8]) -> String {
        let id = newID()
        let sourcePort = 40000 + id % 20000
        let sequence = UInt32.random(in: 1...UInt32.max)
        let start = Date()
        let syn = tcpSegment(address, destination, sourcePort: sourcePort, port: port, sequence: sequence, flags: 0x02)
        send(to: nextHop, type: 0x0800, ipv4Packet(address, destination, 6, syn, id: id))
        let reply = wait(3) { frame in
            guard let parts = ipv4Parts(frame) else { return false }
            if parts.proto == 6, parts.source == destination, frame.count >= parts.payload + 20,
                u16(frame, parts.payload) == port, u16(frame, parts.payload + 2) == sourcePort
            {
                return true
            }
            return self.unreachable(frame, to: destination, proto: 6) != nil
        }
        guard let reply, let parts = ipv4Parts(reply) else { return "silence for 3 s" }
        if parts.proto == 1 {
            return "ICMP unreachable code \(unreachable(reply, to: destination, proto: 6) ?? -1) after \(milliseconds(since: start))"
        }
        let flags = reply[parts.payload + 13]
        if flags & 0x12 == 0x12 {
            let reset = tcpSegment(
                address, destination, sourcePort: sourcePort, port: port, sequence: sequence + 1, flags: 0x04)
            send(to: nextHop, type: 0x0800, ipv4Packet(address, destination, 6, reset, id: id + 1))
            return "SYN-ACK after \(milliseconds(since: start))"
        }
        return flags & 0x04 != 0 ? "RST after \(milliseconds(since: start))" : "flags \(flags)"
    }

    // The next hop for an address off the network: DHCP's router, else the Mac's address.
    func gatewayMAC(hostAddress: [UInt8]) -> (address: [UInt8], mac: [UInt8]) {
        let gateway = lease.router.isEmpty ? hostAddress : lease.router
        let resolved = resolve(gateway)
        say("\(name): gateway \(ipText(gateway)) at \(resolved.map(macText) ?? "no ARP answer; the DHCP server's MAC")")
        return (gateway, resolved ?? lease.serverMAC)
    }
}

// MARK: Network rows

func hostRow(withoutDNSProxy: Bool) {
    guard let net = Net.make("H", mode: .VMNET_HOST_MODE, withoutDNSProxy: withoutDNSProxy),
        let a = Client.on(net, name: "A", macLast: 0x0a), let b = Client.on(net, name: "B", macLast: 0x0b)
    else {
        say("row result: host mode refused")
        return
    }
    defer {
        a.stop()
        b.stop()
        net.release()
    }
    let leased = (a.dhcp(), b.dhcp())
    say("row result: DHCP A \(leased.0), B \(leased.1)")
    guard leased.0 else { return }
    showBridge(holding: net.hostAddress)
    if leased.1, let bMAC = a.resolve(b.address) {
        say("row result: A to B (\(ipText(b.address))) echo \(a.echo(b.address, through: bMAC))/3")
    } else {
        say("row result: A to B: no ARP answer or no lease")
    }
    if let hostMAC = a.resolve(net.hostAddress) {
        say("row result: A to the Mac's \(ipText(net.hostAddress)) at \(macText(hostMAC)) echo \(a.echo(net.hostAddress, through: hostMAC))/3")
    } else {
        say("row result: A to the Mac's \(ipText(net.hostAddress)): no ARP answer")
    }
    say("row result: the Mac's ping to A: \(macPing(a.address)) (A answered \(a.echoesAnswered))")
    let gateway = a.gatewayMAC(hostAddress: net.hostAddress)
    let before = forwardedCount()
    let outside = a.echo([1, 1, 1, 1], through: gateway.mac, count: 20)
    say("row result: A to 1.1.1.1 through \(ipText(gateway.address)): \(outside)/20 echoes; Mac IP before: \(before); after: \(forwardedCount())")
    let servers = a.lease.dns.isEmpty ? [net.hostAddress] : a.lease.dns
    for server in servers {
        let hop = server == gateway.address ? gateway.mac : (a.resolve(server) ?? gateway.mac)
        say("row result: DNS example.com over UDP to \(ipText(server)): \(a.dnsOverUDP(server, through: hop, name: "example.com"))")
        say("row result: TCP 53 to \(ipText(server)): \(a.tcpOpen(server, port: 53, through: hop))")
    }
    say("row result: TCP 22 to the Mac's \(ipText(net.hostAddress)): \(a.tcpOpen(net.hostAddress, port: 22, through: gateway.mac))")
}

func staticRow() {
    for (label, mode) in [("host", vmnet_mode_t.VMNET_HOST_MODE), ("shared", vmnet_mode_t.VMNET_SHARED_MODE)] {
        guard let net = Net.make(label, mode: mode), let a = Client.on(net, name: "\(label) A", macLast: 0x1a),
            let b = Client.on(net, name: "\(label) B", macLast: 0x1b)
        else {
            say("row result: \(label): no network")
            continue
        }
        defer {
            a.stop()
            b.stop()
            net.release()
        }
        guard a.dhcp() else { continue }
        let chosen = [a.address[0], a.address[1], a.address[2], a.address[3] == 200 ? 201 : 200]
        b.address = chosen
        let gratuitous = [0, 1, 8, 0, 6, 4, 0, 1] + b.mac + chosen + [0, 0, 0, 0, 0, 0] + chosen
        b.send(to: broadcastMAC, type: 0x0806, gratuitous)
        say("\(label): B took \(ipText(chosen)) without a lease")
        say("row result: \(label): the Mac's ping to B's \(ipText(chosen)): \(macPing(chosen))")
        if let bMAC = a.resolve(chosen) {
            say("row result: \(label): A to B's \(ipText(chosen)) echo \(a.echo(chosen, through: bMAC))/3")
        } else {
            say("row result: \(label): A to B's \(ipText(chosen)): no ARP answer")
        }
        if let aMAC = b.resolve(a.address) {
            say("row result: \(label): B from \(ipText(chosen)) to A echo \(b.echo(a.address, through: aMAC))/3")
        } else {
            say("row result: \(label): B from \(ipText(chosen)) to A: no ARP answer")
        }
        if let hostMAC = b.resolve(net.hostAddress) {
            say("row result: \(label): B from \(ipText(chosen)) to the Mac's \(ipText(net.hostAddress)) echo \(b.echo(net.hostAddress, through: hostMAC))/3")
        } else {
            say("row result: \(label): B from \(ipText(chosen)) to the Mac: no ARP answer")
        }
        say("\(label): B answered \(b.echoesAnswered) echoes")
    }
}

// A client on each network, echo from one to the other through its gateway, both ways.
func betweenRow(_ first: (String, vmnet_mode_t), _ second: (String, vmnet_mode_t)) {
    guard let one = Net.make(first.0, mode: first.1), let two = Net.make(second.0, mode: second.1) else {
        say("row result: no network")
        return
    }
    defer {
        one.release()
        two.release()
    }
    guard let a = Client.on(one, name: "A on \(first.0)", macLast: 0x2a),
        let b = Client.on(two, name: "B on \(second.0)", macLast: 0x2b)
    else {
        say("row result: no interface")
        return
    }
    defer {
        a.stop()
        b.stop()
    }
    guard a.dhcp(), b.dhcp() else { return }
    let aGateway = a.gatewayMAC(hostAddress: one.hostAddress)
    let bGateway = b.gatewayMAC(hostAddress: two.hostAddress)
    showBridge(holding: one.hostAddress)
    showBridge(holding: two.hostAddress)
    say("\(ipForwarding()); Mac IP before: \(forwardedCount())")
    defer { say("Mac IP after: \(forwardedCount())") }
    say("row result: A on \(first.0) to B on \(second.0) (\(ipText(b.address))) echo \(a.echo(b.address, through: aGateway.mac))/3")
    say("row result: B on \(second.0) to A on \(first.0) (\(ipText(a.address))) echo \(b.echo(a.address, through: bGateway.mac))/3")
    say("row result: A on \(first.0) to the Mac's \(ipText(two.hostAddress)) on \(second.0) echo \(a.echo(two.hostAddress, through: aGateway.mac))/3")
    say("row result: B on \(second.0) to the Mac's \(ipText(one.hostAddress)) on \(first.0) echo \(b.echo(one.hostAddress, through: bGateway.mac))/3")
    say("A answered \(a.echoesAnswered), B answered \(b.echoesAnswered)")
}

func handoffRow() {
    guard let net = Net.make("H1", mode: .VMNET_HOST_MODE), let a = Client.on(net, name: "A on H1", macLast: 0x3a)
    else {
        say("row result: no network")
        return
    }
    defer {
        a.stop()
        net.release()
    }
    guard a.dhcp() else { return }
    guard let rebuilt = Net.rebuilt("H1 rebuilt", from: net) else {
        say("row result: no rebuilt network")
        return
    }
    defer { rebuilt.release() }
    guard let b = Client.on(rebuilt, name: "B on H1 rebuilt", macLast: 0x3b) else {
        say("row result: no interface on the rebuilt network")
        return
    }
    defer { b.stop() }
    say("row result: B's DHCP on the rebuilt network: \(b.dhcp())")
    if let aMAC = b.resolve(a.address) {
        say("row result: B to A (\(ipText(a.address))) echo \(b.echo(a.address, through: aMAC))/3")
    } else {
        say("row result: B to A: no ARP answer")
    }
}

func subnetRow() {
    // Each range as its network's address and as the address vmnet reports a default network by, its gateway's.
    let ranges = [
        ("192.168.209.0", "192.168.209.10"), ("10.77.0.0", "10.77.0.10"), ("172.30.77.0", "172.30.77.10"),
        ("192.168.209.1", "192.168.209.10"), ("10.77.0.1", "10.77.0.10"), ("172.30.77.1", "172.30.77.10"),
    ]
    let modes = [("host", vmnet_mode_t.VMNET_HOST_MODE), ("shared", vmnet_mode_t.VMNET_SHARED_MODE)]
    let clientMAC: [UInt8] = [0x02, 0x4e, 0x57, 0x02, 0x00, 0x4a]
    for (modeName, mode) in modes {
        for (range, reserved) in ranges {
            for reserving in [false, true] {
                let label = "\(modeName) \(range)/24\(reserving ? " reserving \(reserved)" : "")"
                say("-- \(label)")
                guard
                    let net = Net.make(
                        label, mode: mode, subnet: (range, "255.255.255.0"),
                        reservation: reserving ? Net.Reservation(mac: clientMAC, address: ipBytes(reserved)) : nil)
                else {
                    say("row result: \(label): no network")
                    continue
                }
                guard let a = Client.on(net, name: "\(label) A", macLast: 0x4a) else {
                    say("row result: \(label): interface refused")
                    net.release()
                    continue
                }
                let leased = a.dhcp()
                var traffic = "no lease"
                if leased {
                    showBridge(holding: net.hostAddress)
                    let echoes = a.resolve(net.hostAddress).map { a.echo(net.hostAddress, through: $0) } ?? 0
                    traffic = "lease \(ipText(a.address)), A to the Mac \(echoes)/3, the Mac's ping: \(macPing(a.address))"
                }
                say("row result: \(label): \(traffic)")
                a.stop()
                net.release()
            }
        }
    }
}

// MARK: Guest networking

final class Listener: @unchecked Sendable {
    let port: Int
    private let socket: Int32
    private let lock = NSLock()
    private var peers: [String] = []

    init?(on address: [UInt8]) {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        self.socket = socket
        var reuse: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var bound = sockaddr_in()
        bound.sin_family = sa_family_t(AF_INET)
        bound.sin_addr.s_addr = address.withUnsafeBytes { $0.load(as: UInt32.self) }
        let bindStatus = withUnsafePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindStatus == 0, listen(socket, 8) == 0 else {
            say("listener on \(ipText(address)): bind or listen failed, errno \(errno)")
            close(socket)
            return nil
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        port = Int(UInt16(bigEndian: bound.sin_port))
        let lock = lock
        Thread.detachNewThread { [weak self] in
            while true {
                var peer = sockaddr_in()
                var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let accepted = withUnsafeMutablePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(socket, $0, &size) }
                }
                guard accepted >= 0 else { return }
                let from = withUnsafeBytes(of: peer.sin_addr.s_addr) { ipText(Array($0)) }
                lock.withLock { self?.peers.append(from) }
                say("listener accepted a connection from \(from)")
                close(accepted)
            }
        }
    }

    var accepted: [String] { lock.withLock { peers } }
}

let guestLimit = 60.0

@MainActor
func bootGuest(_ guest: URL, work: URL, kind: String) async {
    guard let net = Net.make("P2 host", mode: .VMNET_HOST_MODE),
        let c = Client.on(net, name: "C", macLast: 0x5c)
    else {
        say("result: no host-mode network or interface")
        return
    }
    let leased = await Task.detached { c.dhcp() }.value
    guard leased else {
        say("result: C got no lease")
        return
    }
    let host = net.hostAddress
    guard let listener = Listener(on: host) else {
        say("result: no listener on the Mac's \(ipText(host))")
        return
    }
    say("listener on \(ipText(host)):\(listener.port)")
    let options =
        kind == "outside"
        ? "osmates.peer=1.1.1.1 osmates.probe=1.1.1.1:443 osmates.lookup=example.com"
        : "osmates.peer=\(ipText(c.address)) osmates.probe=\(ipText(host)):\(listener.port) osmates.lookup=example.com"
    let log = work.appending(path: "p2-\(kind).console.log")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let configuration = VZVirtualMachineConfiguration()
    configuration.cpuCount = 1
    configuration.memorySize = 512 << 20
    configuration.platform = VZGenericPlatformConfiguration()
    let boot = VZLinuxBootLoader(kernelURL: guest.appending(path: "Image"))
    boot.initialRamdiskURL = guest.appending(path: "initramfs.cpio.gz")
    boot.commandLine = "console=hvc0 \(options)"
    configuration.bootLoader = boot
    let console = VZVirtioConsoleDeviceSerialPortConfiguration()
    do {
        console.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: log))
    } catch {
        say("result: no console log: \(error)")
        return
    }
    configuration.serialPorts = [console]
    let device = VZVirtioNetworkDeviceConfiguration()
    device.macAddress = VZMACAddress(string: "02:4e:57:02:00:6d")!
    device.attachment = VZVmnetNetworkDeviceAttachment(network: net.ref)
    configuration.networkDevices = [device]
    do { try configuration.validate() } catch {
        say("result: configuration refused: \(error)")
        return
    }
    say("kernel options: \(options)")
    let machine = VZVirtualMachine(configuration: configuration)
    let start = Date()
    let started = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
        let once = Box<Bool>()
        machine.start { result in
            guard once.value == nil else { return }
            once.value = true
            switch result {
            case .success: continuation.resume(returning: "started")
            case .failure(let error): continuation.resume(returning: "failed: \(error.localizedDescription)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + guestLimit) {
            guard once.value == nil else { return }
            once.value = true
            continuation.resume(returning: "no answer in \(Int(guestLimit)) s")
        }
    }
    guard started == "started" else {
        say("result: start \(started)")
        c.stop()
        return
    }
    say("guest started in \(milliseconds(since: start))")
    var printed = 0
    var guestAddress: [UInt8] = []
    var checkedFromTheMac = false
    let wanted = ["peer=", "probe=", "lookup="]
    while Date().timeIntervalSince(start) < guestLimit {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let lines = text.components(separatedBy: .newlines).filter { $0.contains("OSMATES-TEST-GUEST") }
        for line in lines.dropFirst(printed) {
            say("guest: \(line.trimmingCharacters(in: .whitespaces))")
            if let range = line.range(of: "ready address=") {
                let value = line[range.upperBound...].split(separator: "/").first.map(String.init) ?? ""
                if value != "none", !value.isEmpty { guestAddress = ipBytes(value) }
            }
        }
        printed = lines.count
        if !guestAddress.isEmpty, !checkedFromTheMac {
            checkedFromTheMac = true
            let address = guestAddress
            say("result: guest address \(ipText(address)) after \(milliseconds(since: start))")
            let fromC = await Task.detached { () -> String in
                guard let mac = c.resolve(address) else { return "no ARP answer" }
                return "\(c.echo(address, through: mac))/3"
            }.value
            say("result: C to the guest: \(fromC)")
            say("result: the Mac's ping to the guest: \(macPing(address))")
            let http = run("/usr/bin/curl", ["-s", "-m", "5", "http://\(ipText(address)):8080/"])
            say("result: the Mac's HTTP to the guest's 8080: \(http.isEmpty ? "nothing in 5 s" : http.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        if wanted.allSatisfy({ key in lines.contains { $0.contains(key) } }) { break }
        try? await Task.sleep(for: .milliseconds(250))
    }
    if guestAddress.isEmpty { say("result: no guest address in \(Int(guestLimit)) s") }
    say("result: listener accepted \(listener.accepted.isEmpty ? "nothing" : listener.accepted.joined(separator: ", "))")
    say("result: C answered \(c.echoesAnswered) echoes")
    if machine.canStop { try? await machine.stop() }
    c.stop()
}

// MARK: main

let arguments = CommandLine.arguments
say("load average \(loadAverage()); macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
if arguments.count == 3, arguments[1] == "--vmnet" {
    say("row \(arguments[2]); \(ipForwarding())")
    switch arguments[2] {
    case "host": hostRow(withoutDNSProxy: false)
    case "host-nodns": hostRow(withoutDNSProxy: true)
    case "static": staticRow()
    case "two-host": betweenRow(("H1", .VMNET_HOST_MODE), ("H2", .VMNET_HOST_MODE))
    case "host-shared": betweenRow(("H1", .VMNET_HOST_MODE), ("S1", .VMNET_SHARED_MODE))
    case "two-shared": betweenRow(("S1", .VMNET_SHARED_MODE), ("S2", .VMNET_SHARED_MODE))
    case "handoff": handoffRow()
    case "subnet": subnetRow()
    default:
        say("unknown row \(arguments[2])")
        exit(2)
    }
    say("row \(arguments[2]) done")
    exit(0)
}
guard arguments.count == 4, ["peer", "outside"].contains(arguments[3]) else {
    print("usage: vmnet-host-only --vmnet <row> | <test guest> <work dir> peer|outside")
    exit(2)
}
let guest = URL(filePath: arguments[1])
let work = URL(filePath: arguments[2])
try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
Task { @MainActor in
    await bootGuest(guest, work: work, kind: arguments[3])
    say("run \(arguments[3]) done")
    exit(0)
}
RunLoop.main.run()
