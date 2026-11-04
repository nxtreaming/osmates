// Probe for SF-05's paths (P1, P2, P3). It runs a library machine's bundle on
// Virtualization.framework with the framework's NAT, a VZVmnetNetworkDeviceAttachment on a shared-mode network of its
// own, or VZFileHandleNetworkDeviceAttachment on a socketpair whose other end it relays to a vmnet interface started
// without offloads. Evidence, not product code.
//
//   sf05 vm <bundle> <work dir> <nat|vmnet|relay> [mtu]  runs the machine; commands are lines "<n> <command>" in <work dir>/cmd
//   sf05 dns-check <rounds>                             P2: the Mac's sockets to the gateway's port 53, the proxy from a vmnet interface
//   sf05 divert-check <label> <rounds>                   P3: a guest flow through the relay rewritten to a listener on the network's host address
//   sf05 vmnet-check | relay-check | cpu
import AppKit
import Darwin
import Foundation
import Virtualization
import vmnet

setvbuf(stdout, nil, _IOLBF, 0)
let stampFormat: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()
let sayLock = NSLock()
func say(_ s: String) {
    sayLock.lock()
    print("[\(stampFormat.string(from: Date()))] \(s)")
    fflush(stdout)
    sayLock.unlock()
}

// MARK: bytes

@inline(__always) func u16(_ b: UnsafeRawBufferPointer, _ o: Int) -> Int { Int(b[o]) << 8 | Int(b[o + 1]) }
@inline(__always) func u32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
    UInt32(u16(b, o)) << 16 | UInt32(u16(b, o + 2))
}
func onesSum(_ b: UnsafeRawBufferPointer, _ from: Int, _ to: Int, _ initial: UInt32 = 0) -> UInt32 {
    var s = UInt64(initial)
    var i = from
    while i + 1 < to {
        s += UInt64(b[i]) << 8 | UInt64(b[i + 1])
        i += 2
    }
    if i < to { s += UInt64(b[i]) << 8 }
    while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }
    return UInt32(s)
}
func fold(_ s: UInt32) -> UInt16 {
    var s = s
    while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }
    return UInt16(s)
}
func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
func sumBytes(_ a: [UInt8], _ initial: UInt32 = 0) -> UInt32 { a.withUnsafeBytes { onesSum($0, 0, a.count, initial) } }
func checksum(_ a: [UInt8], _ initial: UInt32 = 0) -> [UInt8] { be16(Int(~fold(sumBytes(a, initial)))) }
func v4(_ a: [UInt8]) -> String { a.map { String($0) }.joined(separator: ".") }
func v6(_ a: [UInt8]) -> String {
    var addr = in6_addr()
    withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: a.prefix(16)) }
    var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    inet_ntop(AF_INET6, &addr, &out, socklen_t(out.count))
    return String(cString: out)
}
func macString(_ a: [UInt8]) -> String { a.map { String(format: "%02x", $0) }.joined(separator: ":") }
func bytes(_ b: UnsafeRawBufferPointer, _ from: Int, _ count: Int) -> [UInt8] { Array(b[from..<(from + count)]) }

// MARK: frames

// The checksum state of one frame: IP header and TCP, UDP or ICMPv6 checksum, as complete, partial (the pseudo-header
// sum only, as an offloading sender leaves it), zero (UDP without one) or bad.
func classify(_ b: UnsafeRawBufferPointer) -> String {
    guard b.count >= 14 else { return "runt" }
    var type = u16(b, 12)
    var l3 = 14
    if type == 0x8100 {
        guard b.count >= 18 else { return "runt" }
        type = u16(b, 16)
        l3 = 18
    }
    switch type {
    case 0x0806: return "arp"
    case 0x0800:
        guard b.count >= l3 + 20 else { return "v4/short" }
        let ihl = Int(b[l3] & 0xf) * 4
        let total = u16(b, l3 + 2)
        guard ihl >= 20, b.count >= l3 + ihl else { return "v4/badheader" }
        let ip = fold(onesSum(b, l3, l3 + ihl)) == 0xffff ? "ip-ok" : "ip-BAD"
        let proto = Int(b[l3 + 9])
        let name = proto == 6 ? "tcp" : proto == 17 ? "udp" : proto == 1 ? "icmp" : "p\(proto)"
        if u16(b, l3 + 6) & 0x3fff != 0 { return "v4/\(name)/fragment/\(ip)" }
        guard proto == 6 || proto == 17 else { return "v4/\(name)/\(ip)" }
        guard l3 + total <= b.count, total >= ihl + (proto == 6 ? 20 : 8) else { return "v4/\(name)/truncated" }
        let off = l3 + ihl
        let length = total - ihl
        let pseudo = onesSum(b, l3 + 12, l3 + 20, UInt32(proto) + UInt32(length))
        let field = u16(b, off + (proto == 6 ? 16 : 6))
        let state: String
        if proto == 17 && field == 0 {
            state = "zero"
        } else if fold(onesSum(b, off, off + length, pseudo)) == 0xffff {
            state = "complete"
        } else if field == Int(fold(pseudo)) {
            state = "partial"
        } else {
            state = "BAD"
        }
        return "v4/\(name)/\(state)/\(ip)"
    case 0x86dd:
        guard b.count >= l3 + 40 else { return "v6/short" }
        let next = Int(b[l3 + 6])
        let length = u16(b, l3 + 4)
        let name = next == 6 ? "tcp" : next == 17 ? "udp" : next == 58 ? "icmp6" : "nh\(next)"
        guard next == 6 || next == 17 || next == 58 else { return "v6/\(name)" }
        guard l3 + 40 + length <= b.count else { return "v6/\(name)/truncated" }
        let off = l3 + 40
        let pseudo = onesSum(b, l3 + 8, l3 + 40, UInt32(next) + UInt32(length))
        let field = u16(b, off + (next == 6 ? 16 : next == 17 ? 6 : 2))
        let state: String
        if fold(onesSum(b, off, off + length, pseudo)) == 0xffff {
            state = "complete"
        } else if field == Int(fold(pseudo)) {
            state = "partial"
        } else {
            state = "BAD"
        }
        return "v6/\(name)/\(state)"
    default: return String(format: "type-%04x", type)
    }
}

// DHCP replies and router advertisements, which say what the network gives a guest.
func describeControl(_ b: UnsafeRawBufferPointer) -> String? {
    guard b.count >= 14 else { return nil }
    let type = u16(b, 12)
    if type == 0x0800, b.count >= 34, b[23] == 17 {
        let ihl = Int(b[14] & 0xf) * 4
        let udp = 14 + ihl
        guard b.count >= udp + 8 + 240 else { return nil }
        let sport = u16(b, udp), dport = u16(b, udp + 2)
        guard (sport == 67 && dport == 68) || (sport == 68 && dport == 67) else { return nil }
        return describeDHCP(b, udp + 8, from: macString(bytes(b, 6, 6)))
    }
    if type == 0x86dd, b.count >= 54, b[20] == 58 {
        let icmp = 54
        let kind = Int(b[icmp])
        let src = v6(bytes(b, 22, 16)), dst = v6(bytes(b, 38, 16))
        switch kind {
        case 133: return "RS \(src) -> \(dst) from \(macString(bytes(b, 6, 6)))"
        case 134: return describeRA(b, icmp, src: src, dst: dst, mac: macString(bytes(b, 6, 6)))
        default: return nil
        }
    }
    return nil
}

func describeDHCP(_ b: UnsafeRawBufferPointer, _ p: Int, from: String) -> String {
    var out = "DHCP op=\(b[p]) from \(from) yiaddr=\(v4(bytes(b, p + 16, 4))) siaddr=\(v4(bytes(b, p + 20, 4)))"
    var i = p + 240
    while i + 1 < b.count, b[i] != 255 {
        if b[i] == 0 {
            i += 1
            continue
        }
        let code = Int(b[i]), len = Int(b[i + 1])
        guard i + 2 + len <= b.count else { break }
        let v = bytes(b, i + 2, len)
        switch code {
        case 53: out += " type=\(v[0])"
        case 1: out += " mask=\(v4(v))"
        case 3: out += " router=\(stride(from: 0, to: len, by: 4).map { v4(Array(v[$0..<$0 + 4])) })"
        case 6: out += " dns=\(stride(from: 0, to: len, by: 4).map { v4(Array(v[$0..<$0 + 4])) })"
        case 15: out += " domain=\(String(decoding: v, as: UTF8.self))"
        case 26: out += " mtu=\(Int(v[0]) << 8 | Int(v[1]))"
        case 51: out += " lease=\(v.reduce(0) { $0 << 8 | Int($1) })s"
        case 54: out += " server=\(v4(v))"
        case 119: out += " search(119)=\(v.count)B"
        case 121: out += " classless-routes(121)=\(v)"
        case 108: out += " ipv6-only(108)=\(v)"
        case 114: out += " captive(114)=\(String(decoding: v, as: UTF8.self))"
        default: out += " opt\(code)=\(len)B"
        }
        i += 2 + len
    }
    return out
}

func describeRA(_ b: UnsafeRawBufferPointer, _ icmp: Int, src: String, dst: String, mac: String) -> String {
    let flags = b[icmp + 5]
    var out =
        "RA \(src) -> \(dst) from \(mac) hop=\(b[icmp + 4]) M=\(flags & 0x80 != 0) O=\(flags & 0x40 != 0) "
        + "prf=\((flags >> 3) & 3) lifetime=\(u16(b, icmp + 6))s reachable=\(u32(b, icmp + 8)) retrans=\(u32(b, icmp + 12))"
    var i = icmp + 16
    while i + 2 <= b.count {
        let kind = Int(b[i]), len = Int(b[i + 1]) * 8
        guard len > 0, i + len <= b.count else { break }
        switch kind {
        case 1: out += " sll=\(macString(bytes(b, i + 2, 6)))"
        case 3:
            out +=
                " prefix=\(v6(bytes(b, i + 16, 16)))/\(b[i + 2]) L=\(b[i + 3] & 0x80 != 0) A=\(b[i + 3] & 0x40 != 0) "
                + "valid=\(u32(b, i + 4)) preferred=\(u32(b, i + 8))"
        case 5: out += " mtu=\(u32(b, i + 4))"
        case 24: out += " route-info(24) len=\(len)"
        case 25:
            let addresses = stride(from: i + 8, to: i + len, by: 16).map { v6(bytes(b, $0, 16)) }
            out += " rdnss=\(addresses) lifetime=\(u32(b, i + 4))"
        case 31: out += " dnssl(31) len=\(len)"
        default: out += " opt\(kind) len=\(len)"
        }
        i += len
    }
    return out
}

// MARK: vmnet

final class Net {
    let ref: vmnet_network_ref
    init(mtu: UInt32? = nil) {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let configuration = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status) else {
            fatalError("vmnet_network_configuration_create \(status.rawValue)")
        }
        if let mtu { say("vmnet_network_configuration_set_mtu(\(mtu)) = \(vmnet_network_configuration_set_mtu(configuration, mtu).rawValue)") }
        guard let network = vmnet_network_create(configuration, &status) else {
            fatalError("vmnet_network_create \(status.rawValue)")
        }
        ref = network
    }
    var subnet: (address: [UInt8], mask: [UInt8]) {
        var a = in_addr(), m = in_addr()
        vmnet_network_get_ipv4_subnet(ref, &a, &m)
        return (withUnsafeBytes(of: a.s_addr) { Array($0) }, withUnsafeBytes(of: m.s_addr) { Array($0) })
    }
    var prefix6: (address: [UInt8], length: Int) {
        var p = in6_addr()
        var length: UInt8 = 0
        vmnet_network_get_ipv6_prefix(ref, &p, &length)
        return (withUnsafeBytes(of: p) { Array($0) }, Int(length))
    }
    var description: String {
        "subnet \(v4(subnet.address)) mask \(v4(subnet.mask)), IPv6 prefix \(v6(prefix6.address))/\(prefix6.length)"
    }
}

final class Iface {
    let ref: interface_ref
    let maxPacket: Int
    let readMax: Int
    let writeMax: Int
    let parameters: [String]
    let queue: DispatchQueue

    private init(ref: interface_ref, maxPacket: Int, readMax: Int, writeMax: Int, parameters: [String], queue: DispatchQueue) {
        self.ref = ref
        self.maxPacket = maxPacket
        self.readMax = readMax
        self.writeMax = writeMax
        self.parameters = parameters
        self.queue = queue
    }

    static func start(_ net: Net, offloads: Bool) -> Iface? { start(net, mode: offloads ? "csum+tso" : "none") }

    static func start(_ net: Net, mode: String) -> Iface? {
        let description = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, false)
        if mode.contains("csum") { xpc_dictionary_set_bool(description, vmnet_enable_checksum_offload_key, true) }
        if mode.contains("tso") { xpc_dictionary_set_bool(description, vmnet_enable_tso_key, true) }
        let queue = DispatchQueue(label: "s9.vmnet", qos: .userInitiated)
        let done = DispatchSemaphore(value: 0)
        var status = vmnet_return_t.VMNET_FAILURE
        var maxPacket = 0, readMax = 0, writeMax = 0
        var names: [String] = []
        guard
            let ref = vmnet_interface_start_with_network(net.ref, description, queue, { s, p in
                status = s
                if let p {
                    maxPacket = Int(xpc_dictionary_get_uint64(p, vmnet_max_packet_size_key))
                    readMax = Int(xpc_dictionary_get_uint64(p, vmnet_read_max_packets_key))
                    writeMax = Int(xpc_dictionary_get_uint64(p, vmnet_write_max_packets_key))
                    xpc_dictionary_apply(p) { key, value in
                        var v = "?"
                        if xpc_get_type(value) == XPC_TYPE_UINT64 { v = "\(xpc_uint64_get_value(value))" }
                        else if xpc_get_type(value) == XPC_TYPE_BOOL { v = "\(xpc_bool_get_value(value))" }
                        else if xpc_get_type(value) == XPC_TYPE_STRING { v = String(cString: xpc_string_get_string_ptr(value)!) }
                        names.append("\(String(cString: key))=\(v)")
                        return true
                    }
                }
                done.signal()
            })
        else { return nil }
        done.wait()
        guard status == .VMNET_SUCCESS else {
            say("vmnet_interface_start_with_network status \(status.rawValue)")
            return nil
        }
        return Iface(ref: ref, maxPacket: maxPacket, readMax: max(readMax, 1), writeMax: max(writeMax, 1), parameters: names.sorted(), queue: queue)
    }

    func stop() {
        vmnet_interface_set_event_callback(ref, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
        let done = DispatchSemaphore(value: 0)
        if vmnet_stop_interface(ref, DispatchQueue.global(), { _ in done.signal() }) == .VMNET_SUCCESS { done.wait() }
    }

    func write(_ frames: [[UInt8]]) -> (vmnet_return_t, Int32) {
        let buffers = frames.map { f -> UnsafeMutableRawPointer in
            let p = UnsafeMutableRawPointer.allocate(byteCount: max(f.count, 1), alignment: 16)
            f.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: f.count) }
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let iov = UnsafeMutablePointer<iovec>.allocate(capacity: frames.count)
        let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: frames.count)
        defer {
            iov.deallocate()
            packets.deallocate()
        }
        for i in frames.indices {
            iov[i] = iovec(iov_base: buffers[i], iov_len: frames[i].count)
            packets[i] = vmpktdesc(vm_pkt_size: frames[i].count, vm_pkt_iov: iov + i, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var n = Int32(frames.count)
        let status = vmnet_write(ref, packets, &n)
        return (status, n)
    }

    func read() -> [[UInt8]] {
        let count = readMax
        let size = maxPacket
        let buffers = (0..<count).map { _ in UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16) }
        defer { buffers.forEach { $0.deallocate() } }
        let iov = UnsafeMutablePointer<iovec>.allocate(capacity: count)
        let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: count)
        defer {
            iov.deallocate()
            packets.deallocate()
        }
        for i in 0..<count {
            iov[i] = iovec(iov_base: buffers[i], iov_len: size)
            packets[i] = vmpktdesc(vm_pkt_size: size, vm_pkt_iov: iov + i, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var n = Int32(count)
        guard vmnet_read(ref, packets, &n) == .VMNET_SUCCESS else { return [] }
        return (0..<Int(n)).map { Array(UnsafeRawBufferPointer(start: buffers[$0], count: packets[$0].vm_pkt_size)) }
    }
}

// MARK: vmnet-check

nonisolated(unsafe) var dumpFrames = false
func addresses(_ b: UnsafeRawBufferPointer) -> String {
    guard b.count >= 14 else { return "" }
    let head = "\(macString(bytes(b, 6, 6))) > \(macString(bytes(b, 0, 6)))"
    if u16(b, 12) == 0x86dd, b.count >= 54 {
        return head + " \(v6(bytes(b, 22, 16))) > \(v6(bytes(b, 38, 16))) nh=\(b[20])" + (b[20] == 58 && b.count > 54 ? " icmp6 type \(b[54])" : "")
    }
    if u16(b, 12) == 0x0800, b.count >= 34 { return head + " \(v4(bytes(b, 26, 4))) > \(v4(bytes(b, 30, 4))) p=\(b[23])" }
    return head
}

struct Client {
    let mac: [UInt8] = [0x02, 0x53, 0x39, 0x00, 0x00, 0x01]
    var ip: [UInt8] = []
    var gatewayMAC: [UInt8] = []
    var linkLocal: [UInt8] {
        [0xfe, 0x80, 0, 0, 0, 0, 0, 0, mac[0] ^ 2, mac[1], mac[2], 0xff, 0xfe, mac[3], mac[4], mac[5]]
    }
    var global: [UInt8] = []
    func eth(_ dst: [UInt8], _ type: Int, _ payload: [UInt8]) -> [UInt8] { dst + mac + be16(type) + payload }
    func ipv4(_ src: [UInt8], _ dst: [UInt8], _ proto: UInt8, _ payload: [UInt8], id: Int = 1) -> [UInt8] {
        var h: [UInt8] = [0x45, 0] + be16(20 + payload.count) + be16(id) + [0x40, 0, 64, proto, 0, 0] + src + dst
        let c = checksum(h)
        h[10] = c[0]
        h[11] = c[1]
        return h + payload
    }
    func ipv6(_ src: [UInt8], _ dst: [UInt8], _ next: UInt8, _ hop: UInt8, _ payload: [UInt8]) -> [UInt8] {
        var p = payload
        let off = next == 6 ? 16 : next == 17 ? 6 : 2
        p[off] = 0
        p[off + 1] = 0
        let c = checksum(p, sumBytes(src + dst, UInt32(next) + UInt32(p.count)))
        p[off] = c[0]
        p[off + 1] = c[1]
        return [0x60, 0, 0, 0] + be16(p.count) + [next, hop] + src + dst + p
    }
}

func solicitedNode(_ a: [UInt8]) -> [UInt8] { [0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0xff, a[13], a[14], a[15]] }
func multicastMAC(_ a: [UInt8]) -> [UInt8] { [0x33, 0x33, a[12], a[13], a[14], a[15]] }

func dhcpFrame(_ c: Client, type: UInt8, xid: UInt32, request: [UInt8]? = nil, server: [UInt8]? = nil) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 236)
    b[0] = 1
    b[1] = 1
    b[2] = 6
    b.replaceSubrange(4..<8, with: be32(xid))
    b[10] = 0x80
    b.replaceSubrange(28..<34, with: c.mac)
    b += [99, 130, 83, 99, 53, 1, type]
    if let request { b += [50, 4] + request }
    if let server { b += [54, 4] + server }
    b += [55, 12, 1, 3, 6, 15, 26, 28, 51, 54, 108, 114, 119, 121, 255]
    while b.count < 300 { b.append(0) }
    let udp = be16(68) + be16(67) + be16(8 + b.count) + [0, 0] + b
    return c.eth([0xff, 0xff, 0xff, 0xff, 0xff, 0xff], 0x0800, c.ipv4([0, 0, 0, 0], [255, 255, 255, 255], 17, udp))
}

func dnsQuery(_ name: String, type: Int, id: Int, edns: Int? = nil, dnssecOK: Bool = false) -> [UInt8] {
    var q = be16(id) + [0x01, 0x00] + be16(1) + be16(0) + be16(0) + be16(edns == nil ? 0 : 1)
    for label in name.split(separator: ".") { q += [UInt8(label.utf8.count)] + Array(label.utf8) }
    q += [0] + be16(type) + be16(1)
    if let edns { q += [0] + be16(41) + be16(edns) + [0, 0] + (dnssecOK ? [0x80, 0] : [0, 0]) + be16(0) }
    return q
}

func describeDNS(_ b: UnsafeRawBufferPointer, _ p: Int, _ end: Int) -> String {
    guard end - p >= 12 else { return "short DNS" }
    let flags = u16(b, p + 2)
    return "DNS id=\(u16(b, p)) rcode=\(flags & 0xf) aa=\(flags & 0x400 != 0) tc=\(flags & 0x200 != 0) ra=\(flags & 0x80 != 0) qd=\(u16(b, p + 4)) an=\(u16(b, p + 6)) ns=\(u16(b, p + 8)) ar=\(u16(b, p + 10)) \(end - p)B"
}

func hostAddresses() -> [(name: String, family: Int32, address: [UInt8], text: String)] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var out: [(String, Int32, [UInt8], String)] = []
    var cursor = list
    while let entry = cursor {
        defer { cursor = entry.pointee.ifa_next }
        guard let sa = entry.pointee.ifa_addr else { continue }
        let name = String(cString: entry.pointee.ifa_name)
        if Int32(sa.pointee.sa_family) == AF_INET {
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
            out.append((name, AF_INET, a, v4(a)))
        } else if Int32(sa.pointee.sa_family) == AF_INET6 {
            let a = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
            out.append((name, AF_INET6, a, v6(a)))
        }
    }
    return out
}

func inPrefix(_ a: [UInt8], _ p: [UInt8], _ length: Int) -> Bool {
    for bit in 0..<length where (a[bit / 8] >> (7 - bit % 8)) & 1 != (p[bit / 8] >> (7 - bit % 8)) & 1 { return false }
    return true
}

// The link-layer address getifaddrs gives an interface (AF_LINK), where the design read the Mac's MAC on a network.
func linkAddress(_ name: String) -> [UInt8]? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return nil }
    defer { freeifaddrs(list) }
    var cursor = list
    while let entry = cursor {
        defer { cursor = entry.pointee.ifa_next }
        guard let sa = entry.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_LINK,
            String(cString: entry.pointee.ifa_name) == name
        else { continue }
        let raw = UnsafeRawPointer(sa)
        let nameLength = Int(raw.load(fromByteOffset: 5, as: UInt8.self))
        let addressLength = Int(raw.load(fromByteOffset: 6, as: UInt8.self))
        guard addressLength > 0 else { return [] }
        return Array(UnsafeRawBufferPointer(start: raw.advanced(by: 8 + nameLength), count: addressLength))
    }
    return nil
}

func interfaceHolding(_ address: [UInt8]) -> String? {
    hostAddresses().first { $0.family == AF_INET && $0.address == address }?.name
}

func bridgesReport() -> String {
    let all = hostAddresses()
    let names = Set(all.map(\.name)).filter { $0.hasPrefix("bridge") }.sorted()
    return names.map { name in
        "\(name) mac \(linkAddress(name).map(macString) ?? "-") \(all.filter { $0.name == name }.map(\.text))"
    }.joined(separator: "; ")
}

func parseV4(_ text: String) -> [UInt8] { text.split(separator: ".").compactMap { UInt8($0) } }

func vmnetCheck() {
    let mtuSetting = ProcessInfo.processInfo.environment["SF05_MTU"].flatMap { UInt32($0) }
    let net = Net(mtu: mtuSetting)
    say("network: \(net.description)")
    for offloads in [false, true] {
        guard let i = Iface.start(net, offloads: offloads) else {
            say("start offloads=\(offloads) failed")
            continue
        }
        say("interface offloads=\(offloads): \(i.parameters)")
        i.stop()
    }
    guard let iface = Iface.start(net, offloads: false) else { return }
    var c = Client()
    // (c) the largest frame the interface takes without offloads.
    for size in [1514, 1515, 1518, 1522, 9014, 65550] {
        var f = [0x02, 0x53, 0x39, 0xee, 0xee, 0xee] + c.mac + be16(0x88b5)
        f += [UInt8](repeating: 0x5a, count: size - f.count)
        let (status, n) = iface.write([f])
        say("write of a \(size)-byte frame: status \(status.rawValue) written \(n)")
    }

    var log: [String] = []
    func pump(_ seconds: Double, _ match: (UnsafeRawBufferPointer) -> Bool) -> [[UInt8]] {
        let end = Date().addingTimeInterval(seconds)
        var hits: [[UInt8]] = []
        while Date() < end {
            let frames = iface.read()
            for f in frames {
                f.withUnsafeBytes { b in
                    if let d = describeControl(b) { say("  rx \(d)") }
                    if dumpFrames { say("  rx \(b.count)B \(classify(b)) \(addresses(b))") }
                    // Answer ARP for the client's address and neighbour solicitations for its IPv6 addresses.
                    if b.count >= 42, u16(b, 12) == 0x0806, u16(b, 20) == 1, !c.ip.isEmpty, bytes(b, 38, 4) == c.ip {
                        let reply = c.eth(bytes(b, 6, 6), 0x0806, [0, 1, 8, 0, 6, 4, 0, 2] + c.mac + c.ip + bytes(b, 22, 10))
                        _ = iface.write([reply])
                    }
                    if b.count >= 78, u16(b, 12) == 0x86dd, b[20] == 58, b[54] == 135 {
                        let target = bytes(b, 62, 16)
                        if target == c.linkLocal || target == c.global {
                            let src = bytes(b, 22, 16)
                            let dst = src.allSatisfy({ $0 == 0 }) ? [0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1] : src
                            let na: [UInt8] = [136, 0, 0, 0, 0x60, 0, 0, 0] + target + [2, 1] + c.mac
                            let dmac = dst[0] == 0xff ? multicastMAC(dst) : bytes(b, 6, 6)
                            _ = iface.write([c.eth(dmac, 0x86dd, c.ipv6(target, dst, 58, 255, na))])
                        }
                    }
                    if match(b) { hits.append(f) }
                }
            }
            if !hits.isEmpty { return hits }
            if frames.isEmpty { usleep(5000) }
        }
        return hits
    }

    // (e) DHCP: discover, offer, request, ack.
    let xid: UInt32 = 0x5339_0001
    _ = iface.write([dhcpFrame(c, type: 1, xid: xid)])
    let isDHCP: (UnsafeRawBufferPointer) -> Bool = { b in b.count > 282 && u16(b, 12) == 0x0800 && b[23] == 17 && u16(b, 36) == 68 }
    guard let offer = pump(5, isDHCP).first else {
        say("no DHCP offer")
        return
    }
    var server: [UInt8] = [], dns: [UInt8] = []
    offer.withUnsafeBytes { b in
        let p = 14 + Int(b[14] & 0xf) * 4 + 8
        c.ip = bytes(b, p + 16, 4)
        c.gatewayMAC = bytes(b, 6, 6)
        var i = p + 240
        while i + 1 < b.count, b[i] != 255 {
            if b[i] == 0 {
                i += 1
                continue
            }
            if b[i] == 54 { server = bytes(b, i + 2, 4) }
            if b[i] == 6 { dns = bytes(b, i + 2, 4) }
            i += 2 + Int(b[i + 1])
        }
    }
    _ = iface.write([dhcpFrame(c, type: 3, xid: xid, request: c.ip, server: server)])
    _ = pump(5, isDHCP)
    say("client \(v4(c.ip)), DHCP server \(v4(server)) at \(macString(c.gatewayMAC)), DNS \(v4(dns))")

    // (e) Router solicitation, then the advertisement.
    let rs: [UInt8] = [133, 0, 0, 0, 0, 0, 0, 0, 1, 1] + c.mac
    let allRouters: [UInt8] = [0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]
    _ = iface.write([c.eth(multicastMAC(allRouters), 0x86dd, c.ipv6(c.linkLocal, allRouters, 58, 255, rs))])
    var routerMAC: [UInt8] = [], routerLL: [UInt8] = [], rdnss: [[UInt8]] = []
    if let ra = pump(5, { b in b.count >= 70 && u16(b, 12) == 0x86dd && b[20] == 58 && b[54] == 134 }).first {
        ra.withUnsafeBytes { b in
            routerMAC = bytes(b, 6, 6)
            routerLL = bytes(b, 22, 16)
            var i = 70
            while i + 2 <= b.count {
                let kind = Int(b[i]), len = Int(b[i + 1]) * 8
                guard len > 0, i + len <= b.count else { break }
                if kind == 3, b[i + 3] & 0x40 != 0, b[i + 2] == 64 {
                    c.global = bytes(b, i + 16, 8) + Array(c.linkLocal[8..<16])
                }
                if kind == 25 { rdnss += stride(from: i + 8, to: i + len, by: 16).map { bytes(b, $0, 16) } }
                i += len
            }
        }
    } else {
        say("no router advertisement in 5 s")
    }
    say("client IPv6 link-local \(v6(c.linkLocal)), SLAAC \(c.global.isEmpty ? "none" : v6(c.global)); router \(routerLL.isEmpty ? "none" : v6(routerLL)) at \(macString(routerMAC)); RDNSS \(rdnss.map(v6))")

    // (e) The Mac's addresses on the network.
    let (subnet, mask) = net.subnet
    let prefixLength = mask.reduce(0) { $0 + $1.nonzeroBitCount }
    let all = hostAddresses()
    let bridges = Set(all.filter { $0.family == AF_INET && inPrefix($0.address, subnet, prefixLength) }.map(\.name))
    for name in bridges.sorted() {
        say("the Mac's interface on the network: \(name): \(all.filter { $0.name == name }.map(\.text))")
    }
    let (p6, p6len) = net.prefix6
    say("the Mac's addresses in \(v6(p6))/\(p6len): \(all.filter { $0.family == AF_INET6 && p6len > 0 && inPrefix($0.address, p6, p6len) }.map { "\($0.name) \($0.text)" })")

    func ifconfig(_ name: String) {
        let p = Process()
        p.executableURL = URL(filePath: "/sbin/ifconfig")
        p.arguments = [name]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        p.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        say("ifconfig \(name): " + text.split(separator: "\n").filter { $0.contains("inet") || $0.contains("mtu") }.joined(separator: " | "))
    }
    for name in bridges.sorted() { ifconfig(name) }
    let settle = Double(ProcessInfo.processInfo.environment["SF05_SETTLE"] ?? "0") ?? 0
    if settle > 0 {
        _ = pump(settle, { _ in false })
        for name in bridges.sorted() { ifconfig(name) }
    }
    // Reachability from the client: ICMP echo to the Mac and beyond, both families.
    func echo4(_ dst: [UInt8], id: Int) -> Bool {
        var icmp: [UInt8] = [8, 0, 0, 0] + be16(0x5339) + be16(id) + Array("s9-echo".utf8)
        let ck = checksum(icmp)
        icmp[2] = ck[0]
        icmp[3] = ck[1]
        _ = iface.write([c.eth(c.gatewayMAC, 0x0800, c.ipv4(c.ip, dst, 1, icmp, id: id))])
        return !pump(3, { b in b.count >= 42 && u16(b, 12) == 0x0800 && b[23] == 1 && b[34] == 0 && u16(b, 40) == id }).isEmpty
    }
    func echo6(_ src: [UInt8], _ dst: [UInt8], id: Int) -> Bool {
        let icmp: [UInt8] = [128, 0, 0, 0] + be16(0x5339) + be16(id) + Array("s9-echo".utf8)
        _ = iface.write([c.eth(routerMAC.isEmpty ? c.gatewayMAC : routerMAC, 0x86dd, c.ipv6(src, dst, 58, 64, icmp))])
        return !pump(3, { b in b.count >= 62 && u16(b, 12) == 0x86dd && b[20] == 58 && b[54] == 129 && u16(b, 60) == id }).isEmpty
    }
    let gateway = Array(subnet[0..<3]) + [subnet[3] | 1]
    say("echo to the gateway \(v4(gateway)): \(echo4(gateway, id: 1))")
    say("echo to 1.1.1.1 through NAT44: \(echo4([1, 1, 1, 1], id: 2))")
    if !routerLL.isEmpty { say("echo from link-local to the router \(v6(routerLL)): \(echo6(c.linkLocal, routerLL, id: 3))") }
    for a in all where a.family == AF_INET6 && bridges.contains(a.name) && a.address[0] != 0xfe {
        dumpFrames = true
        say("echo from SLAAC to the Mac's \(a.text): \(c.global.isEmpty ? false : echo6(c.global, a.address, id: 4))")
        say("echo from link-local to the Mac's \(a.text): \(echo6(c.linkLocal, a.address, id: 6))")
        dumpFrames = false
    }
    if !c.global.isEmpty {
        say("echo to 2606:4700:4700::1111 through NAT66: \(echo6(c.global, [0x26, 0x06, 0x47, 0x00, 0x47, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11], id: 5))")
    }

    // DNS through the server DHCP names, and through RDNSS.
    func dns4(_ server: [UInt8], _ name: String, _ type: Int, id: Int) {
        let q = dnsQuery(name, type: type, id: id)
        let udp = be16(53000 + id) + be16(53) + be16(8 + q.count) + [0, 0] + q
        _ = iface.write([c.eth(c.gatewayMAC, 0x0800, c.ipv4(c.ip, server, 17, udp, id: 100 + id))])
        let r = pump(5, { b in b.count >= 54 && u16(b, 12) == 0x0800 && b[23] == 17 && u16(b, 34) == 53 && u16(b, 36) == 53000 + id })
        say("DNS \(name) type \(type) to \(v4(server)): \(r.first.map { f in f.withUnsafeBytes { describeDNS($0, 42, $0.count) } } ?? "no answer in 5 s")")
    }
    func dns6(_ server: [UInt8], _ name: String, _ type: Int, id: Int) {
        let q = dnsQuery(name, type: type, id: id)
        let udp = be16(53000 + id) + be16(53) + be16(8 + q.count) + [0, 0] + q
        _ = iface.write([c.eth(routerMAC.isEmpty ? c.gatewayMAC : routerMAC, 0x86dd, c.ipv6(c.global.isEmpty ? c.linkLocal : c.global, server, 17, 64, udp))])
        let r = pump(5, { b in b.count >= 62 && u16(b, 12) == 0x86dd && b[20] == 17 && u16(b, 54) == 53 && u16(b, 56) == 53000 + id })
        say("DNS \(name) type \(type) to \(v6(server)): \(r.first.map { f in f.withUnsafeBytes { describeDNS($0, 62, $0.count) } } ?? "no answer in 5 s")")
    }
    if !dns.isEmpty {
        dns4(dns, "example.org", 1, id: 1)
        dns4(dns, "example.org", 28, id: 2)
        dns4(dns, "s9-nxdomain-\(UInt32.random(in: 0...UInt32.max)).example.org", 1, id: 3)
    }
    for (index, server) in rdnss.enumerated() { dns6(server, "example.org", 28, id: 10 + index) }
    log.append("done")
    iface.stop()
    say("vmnet-check done")
}

// MARK: relay

final class Counters {
    let lock = NSLock()
    var frames = 0, bytes = 0, maxFrame = 0, drops = 0, retries = 0, errors = 0
    var classes: [String: Int] = [:]
    func reset() -> String {
        lock.lock()
        defer { lock.unlock() }
        let s = "frames=\(frames) bytes=\(bytes) max=\(maxFrame) drops=\(drops) retries=\(retries) errors=\(errors) classes=\(classes.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" })"
        frames = 0
        bytes = 0
        maxFrame = 0
        drops = 0
        retries = 0
        errors = 0
        classes = [:]
        return s
    }
}

// P3's divert seam: a guest TCP flow to original:originalPort is rewritten to host:hostPort, the network's host
// address, and its replies back, so that the Mac's TCP ends the flow. IPv4 without offloads, checksums recomputed.
struct Divert {
    let original: [UInt8]
    let originalPort: Int
    let host: [UInt8]
    let hostPort: Int

    private func put16(_ p: UnsafeMutableRawPointer, _ o: Int, _ v: Int) {
        p.storeBytes(of: UInt8((v >> 8) & 0xff), toByteOffset: o, as: UInt8.self)
        p.storeBytes(of: UInt8(v & 0xff), toByteOffset: o + 1, as: UInt8.self)
    }

    private func tcp(_ p: UnsafeMutableRawPointer, _ count: Int) -> Int? {
        let b = UnsafeRawBufferPointer(start: p, count: count)
        guard count >= 54, u16(b, 12) == 0x0800, b[23] == 6 else { return nil }
        let ihl = Int(b[14] & 0xf) * 4
        guard ihl >= 20, count >= 14 + ihl + 20 else { return nil }
        return 14 + ihl
    }

    private func refresh(_ p: UnsafeMutableRawPointer, _ count: Int, _ l4: Int) {
        let b = UnsafeRawBufferPointer(start: p, count: count)
        let total = u16(b, 16)
        let ihl = l4 - 14
        put16(p, 24, 0)
        put16(p, 24, Int(~fold(onesSum(b, 14, l4))))
        let length = total - ihl
        put16(p, l4 + 16, 0)
        let pseudo = onesSum(b, 26, 34, UInt32(6) + UInt32(length))
        put16(p, l4 + 16, Int(~fold(onesSum(b, l4, l4 + length, pseudo))))
    }

    func outbound(_ p: UnsafeMutableRawPointer, _ count: Int) {
        guard let l4 = tcp(p, count) else { return }
        let b = UnsafeRawBufferPointer(start: p, count: count)
        guard bytes(b, 30, 4) == original, u16(b, l4 + 2) == originalPort else { return }
        if b[l4 + 13] & 0x02 != 0 { say("divert: SYN from \(v4(bytes(b, 26, 4))):\(u16(b, l4)) to \(v4(original)):\(originalPort) -> \(v4(host)):\(hostPort)") }
        for (i, v) in host.enumerated() { p.storeBytes(of: v, toByteOffset: 30 + i, as: UInt8.self) }
        put16(p, l4 + 2, hostPort)
        refresh(p, count, l4)
    }

    func inbound(_ p: UnsafeMutableRawPointer, _ count: Int) {
        guard let l4 = tcp(p, count) else { return }
        let b = UnsafeRawBufferPointer(start: p, count: count)
        guard bytes(b, 26, 4) == host, u16(b, l4) == hostPort else { return }
        if b[l4 + 13] & 0x12 == 0x12 { say("divert: SYN-ACK from \(v4(host)):\(hostPort) back as \(v4(original)):\(originalPort)") }
        for (i, v) in original.enumerated() { p.storeBytes(of: v, toByteOffset: 26 + i, as: UInt8.self) }
        put16(p, l4, originalPort)
        refresh(p, count, l4)
    }
}

// A socketpair whose one end is the guest's network device and whose other end is pumped to and from an interface on
// `net`, without offloads.
final class Relay {
    let fds: [Int32]
    let iface: Iface
    let mtu: Int
    let toHost = Counters(), toGuest = Counters()
    nonisolated(unsafe) static var classifying = false
    private let stopped = NSLock()
    private var isStopped = false
    private var thread: Thread?

    nonisolated(unsafe) static var offloads = "none"
    nonisolated(unsafe) static var divert: Divert?

    init?(net: Net, mtu: Int = 1500) {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
            say("socketpair errno \(errno)")
            return nil
        }
        for fd in pair {
            var send: Int32 = 1 << 20, receive: Int32 = 4 << 20
            let a = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &send, socklen_t(MemoryLayout<Int32>.size))
            let b = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receive, socklen_t(MemoryLayout<Int32>.size))
            if a != 0 || b != 0 { say("setsockopt fd \(fd): SO_SNDBUF \(a) SO_RCVBUF \(b) errno \(errno)") }
        }
        _ = fcntl(pair[1], F_SETFL, fcntl(pair[1], F_GETFL) | O_NONBLOCK)
        guard let iface = Iface.start(net, mode: Relay.offloads) else { return nil }
        fds = pair
        self.iface = iface
        self.mtu = mtu
        say("relay: socketpair \(pair), interface offloads \(Relay.offloads) \(iface.parameters)")
        startPumps()
    }

    var attachment: VZFileHandleNetworkDeviceAttachment {
        let a = VZFileHandleNetworkDeviceAttachment(fileHandle: FileHandle(fileDescriptor: fds[0], closeOnDealloc: false))
        a.maximumTransmissionUnit = mtu
        return a
    }

    var stoppedNow: Bool {
        stopped.lock()
        defer { stopped.unlock() }
        return isStopped
    }

    private func startPumps() {
        let fd = fds[1]
        let iface = self.iface
        let counters = toHost
        // Guest to host: frames the framework wrote, in batches, to vmnet.
        let t = Thread { [weak self] in
            let batch = min(iface.writeMax, 64)
            let size = 65_550
            let buffers = (0..<batch).map { _ in UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16) }
            let iov = UnsafeMutablePointer<iovec>.allocate(capacity: batch)
            let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: batch)
            while let self, !self.stoppedNow {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, 200) > 0 else { continue }
                var n = 0
                var sizes = [Int](repeating: 0, count: batch)
                while n < batch {
                    let r = recv(fd, buffers[n], size, 0)
                    if r <= 0 { break }
                    sizes[n] = r
                    n += 1
                }
                guard n > 0 else { continue }
                var total = 0, largest = 0
                var seen: [String: Int] = [:]
                for i in 0..<n {
                    total += sizes[i]
                    largest = max(largest, sizes[i])
                    iov[i] = iovec(iov_base: buffers[i], iov_len: sizes[i])
                    packets[i] = vmpktdesc(vm_pkt_size: sizes[i], vm_pkt_iov: iov + i, vm_pkt_iovcnt: 1, vm_flags: 0)
                    if let divert = Relay.divert { divert.outbound(buffers[i], sizes[i]) }
                    let b = UnsafeRawBufferPointer(start: buffers[i], count: sizes[i])
                    if Relay.classifying { seen[classify(b), default: 0] += 1 }
                    if let d = describeControl(b) { say("guest> \(d)") }
                }
                var count = Int32(n)
                let status = vmnet_write(iface.ref, packets, &count)
                counters.lock.lock()
                counters.frames += n
                counters.bytes += total
                counters.maxFrame = max(counters.maxFrame, largest)
                if status != .VMNET_SUCCESS { counters.errors += 1 }
                counters.drops += n - Int(count)
                for (k, v) in seen { counters.classes[k, default: 0] += v }
                counters.lock.unlock()
            }
        }
        t.qualityOfService = .userInitiated
        t.start()
        thread = t

        // Host to guest: what vmnet delivers, to the framework's end, one datagram a frame.
        let guestCounters = toGuest
        let readMax = iface.readMax, size = iface.maxPacket
        let buffers = (0..<readMax).map { _ in UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16) }
        let iov = UnsafeMutablePointer<iovec>.allocate(capacity: readMax)
        let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: readMax)
        vmnet_interface_set_event_callback(iface.ref, .VMNET_INTERFACE_PACKETS_AVAILABLE, iface.queue) { [weak self] _, _ in
            guard let self, !self.stoppedNow else { return }
            while true {
                for i in 0..<readMax {
                    iov[i] = iovec(iov_base: buffers[i], iov_len: size)
                    packets[i] = vmpktdesc(vm_pkt_size: size, vm_pkt_iov: iov + i, vm_pkt_iovcnt: 1, vm_flags: 0)
                }
                var n = Int32(readMax)
                guard vmnet_read(iface.ref, packets, &n) == .VMNET_SUCCESS, n > 0 else { return }
                var total = 0, largest = 0, drops = 0, retries = 0
                var seen: [String: Int] = [:]
                for i in 0..<Int(n) {
                    let length = packets[i].vm_pkt_size
                    total += length
                    largest = max(largest, length)
                    if let divert = Relay.divert { divert.inbound(buffers[i], length) }
                    let b = UnsafeRawBufferPointer(start: buffers[i], count: length)
                    if Relay.classifying { seen[classify(b), default: 0] += 1 }
                    if let d = describeControl(b) { say("host> \(d)") }
                    var attempts = 0
                    while send(fd, buffers[i], length, 0) < 0 {
                        guard errno == ENOBUFS || errno == EAGAIN, attempts < 2000 else {
                            drops += 1
                            break
                        }
                        attempts += 1
                        retries += 1
                        usleep(5)
                    }
                }
                guardCounters(guestCounters, frames: Int(n), bytes: total, largest: largest, drops: drops, retries: retries, seen: seen)
            }
        }
    }

    func stop() {
        stopped.lock()
        isStopped = true
        stopped.unlock()
        iface.stop()
        thread = nil
        // The framework's end is closed by whoever closes the attachment's handle; the harness closes both here.
        close(fds[1])
        close(fds[0])
    }
}

func guardCounters(_ c: Counters, frames: Int, bytes: Int, largest: Int, drops: Int, retries: Int, seen: [String: Int]) {
    c.lock.lock()
    c.frames += frames
    c.bytes += bytes
    c.maxFrame = max(c.maxFrame, largest)
    c.drops += drops
    c.retries += retries
    for (k, v) in seen { c.classes[k, default: 0] += v }
    c.lock.unlock()
}

func processCPU() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
}

// MARK: vm

@MainActor final class Harness: NSObject, VZVirtualMachineDelegate {
    let bundle: URL
    let work: URL
    let settings: [String: Any]
    var vm: VZVirtualMachine!
    var configuration: VZVirtualMachineConfiguration!
    var net: Net?
    var relay: Relay?
    var mtu = 1500
    var kind = "nat"

    init(bundle: URL, work: URL) throws {
        self.bundle = bundle
        self.work = work
        settings = try JSONSerialization.jsonObject(with: Data(contentsOf: bundle.appending(path: "config.json"))) as! [String: Any]
    }

    var isMac: Bool { (settings["operatingSystem"] as? String) == "macOS" }

    func makeConfiguration(_ attachment: VZNetworkDeviceAttachment?) throws -> VZVirtualMachineConfiguration {
        let c = VZVirtualMachineConfiguration()
        let environment = ProcessInfo.processInfo.environment
        c.cpuCount = environment["SF05_CPUS"].flatMap { Int($0) } ?? settings["cpuCount"] as! Int
        c.memorySize = environment["SF05_MEMORY_GIB"].flatMap { UInt64($0) }.map { $0 << 30 } ?? UInt64(settings["memorySize"] as! Int)
        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        let identifier = try Data(contentsOf: bundle.appending(path: "machine-identifier.bin"))
        if isMac {
            let platform = VZMacPlatformConfiguration()
            platform.hardwareModel = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: bundle.appending(path: "hardware-model.bin")))!
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: bundle.appending(path: "auxiliary-storage.bin"))
            platform.machineIdentifier = VZMacMachineIdentifier(dataRepresentation: identifier)!
            c.platform = platform
            c.bootLoader = VZMacOSBootLoader()
            let display = settings["display"] as? [String: Any]
            let graphics = VZMacGraphicsDeviceConfiguration()
            graphics.displays = [
                VZMacGraphicsDisplayConfiguration(
                    widthInPixels: display?["width"] as? Int ?? 1920, heightInPixels: display?["height"] as? Int ?? 1200, pixelsPerInch: 144)
            ]
            c.graphicsDevices = [graphics]
            c.keyboards = [VZMacKeyboardConfiguration()]
            c.pointingDevices = [VZMacTrackpadConfiguration()]
        } else {
            let platform = VZGenericPlatformConfiguration()
            platform.machineIdentifier = VZGenericMachineIdentifier(dataRepresentation: identifier)!
            c.platform = platform
            let boot = VZEFIBootLoader()
            boot.variableStore = VZEFIVariableStore(url: bundle.appending(path: "nvram.bin"))
            c.bootLoader = boot
        }
        var disks: [VZStorageDeviceConfiguration] = [
            VZVirtioBlockDeviceConfiguration(
                attachment: try VZDiskImageStorageDeviceAttachment(
                    url: bundle.appending(path: "disk.img"), readOnly: false, cachingMode: .cached, synchronizationMode: .full))
        ]
        let seed = bundle.appending(path: "cidata.iso")
        if FileManager.default.fileExists(atPath: seed.path) {
            disks.append(VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: seed, readOnly: true)))
        }
        c.storageDevices = disks
        let network = (settings["network"] as! [String: Any])["nat"] as! [String: Any]
        let device = VZVirtioNetworkDeviceConfiguration()
        device.macAddress = VZMACAddress(string: network["macAddress"] as! String)!
        device.attachment = attachment
        c.networkDevices = [device]
        c.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        let log = work.appending(path: "console.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: handle)
        c.serialPorts = [console]
        try c.validate()
        return c
    }

    // nat: the framework's NAT; vmnet: VZVmnetNetworkDeviceAttachment on the harness's own shared-mode network, which
    // stands for a shared network; relay: the file handle relayed to an interface on that network.
    func newAttachment(_ kind: String, newNetwork: Bool = false) -> VZNetworkDeviceAttachment? {
        relay?.stop()
        relay = nil
        switch kind {
        case "nat":
            return VZNATNetworkDeviceAttachment()
        case "vmnet":
            if net == nil || newNetwork {
                net = Net()
                say("vmnet network: \(net!.description)")
            }
            return VZVmnetNetworkDeviceAttachment(network: net!.ref)
        case "relay":
            if net == nil || newNetwork {
                net = Net(mtu: mtu == 1500 ? nil : UInt32(mtu))
                say("relay network: \(net!.description)")
            }
            relay = Relay(net: net!, mtu: mtu)
            return relay?.attachment
        default:
            return nil
        }
    }

    var attachmentName: String {
        guard let a = vm.networkDevices.first?.attachment else { return "nil" }
        return String(describing: type(of: a))
    }

    var device: VZNetworkDevice { vm.networkDevices[0] }

    func boot(_ kind: String) async throws {
        self.kind = kind
        configuration = try makeConfiguration(newAttachment(kind))
        vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        try await vm.start()
        say("started with \(kind)")
    }

    func settle() async -> String {
        try? await Task.sleep(for: .seconds(1))
        return "after 1 s the attachment is \(attachmentName)"
    }

    func run(_ command: String) async throws -> String {
        let words = command.split(separator: " ").map(String.init)
        switch words.first ?? "" {
        case "swap":
            // P1 (a): a running device's attachment set to another kind, without nil first.
            let a = newAttachment(words[1], newNetwork: words.contains("newnet"))
            say("setting \(words[1]) directly over \(attachmentName)")
            device.attachment = a
            say("set; attachment now \(attachmentName)")
            return await settle()
        case "attach":
            // nil, 2 s, a new attachment: ADR-0109's join and the restore's link cycle.
            device.attachment = nil
            say("attachment nil")
            try? await Task.sleep(for: .seconds(2))
            let a = newAttachment(words[1], newNetwork: words.contains("newnet"))
            device.attachment = a
            say("attached \(words[1]); attachment now \(attachmentName)")
            return await settle()
        case "detach":
            say("setting nil over \(attachmentName)")
            device.attachment = nil
            if kind == "relay" {
                relay?.stop()
                relay = nil
            }
            say("nil set")
            return await settle()
        case "reattach":
            let a = newAttachment(words.count > 1 ? words[1] : kind, newNetwork: words.contains("newnet"))
            say("setting \(words.count > 1 ? words[1] : kind) over \(attachmentName)")
            device.attachment = a
            say("set; attachment now \(attachmentName)")
            return await settle()
        case "att":
            return "attachment \(attachmentName), state \(vm.state.rawValue)"
        case "gwmac":
            let address = parseV4(words[1])
            let name = interfaceHolding(address)
            return "gateway \(words[1]) is on \(name ?? "no interface") with MAC \(name.flatMap(linkAddress).map(macString) ?? "-"); bridges: \(bridgesReport())"
        case "bridges":
            return bridgesReport()
        case "mtu":
            mtu = Int(words[1])!
            return "mtu \(mtu) for the next relay"
        case "offloads":
            Relay.offloads = words[1]
            return "offloads \(Relay.offloads) for the next relay"
        case "classify":
            Relay.classifying = words[1] == "on"
            return "classify \(Relay.classifying)"
        case "report":
            let cpu = processCPU()
            return "cpu=\(String(format: "%.3f", cpu)) toHost[\(relay?.toHost.reset() ?? "-")] toGuest[\(relay?.toGuest.reset() ?? "-")]"
        case "validate":
            do {
                try configuration.validateSaveRestoreSupport()
                return "validateSaveRestoreSupport passed (\(kind))"
            } catch {
                return "validateSaveRestoreSupport failed: \(error)"
            }
        case "sleep":
            try? await Task.sleep(for: .seconds(Double(words[1]) ?? 1))
            return "slept"
        case "pause":
            try await vm.pause()
            return "paused"
        case "resume":
            try await vm.resume()
            return "resumed"
        case "save":
            // Paused, saved, and the disk cloned beside the state, so that each restore starts from the saved disk.
            let url = URL(filePath: words[1])
            var clock = ContinuousClock.now
            if vm.state == .running { try await vm.pause() }
            let paused = ContinuousClock.now - clock
            clock = ContinuousClock.now
            try await vm.saveMachineStateTo(url: url)
            let saved = ContinuousClock.now - clock
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int ?? 0) >> 20
            let disk = url.path + ".disk"
            unlink(disk)
            let cloned = clonefile(bundle.appending(path: "disk.img").path, disk, 0)
            return "paused in \(paused), saved in \(saved), \(size) MiB, attachment at save \(attachmentName), disk clone \(cloned == 0 ? "made" : "failed errno \(errno)")"
        case "restore":
            // restore <state> <kind> [newnet] [nil] [reattach=<s>] [cycle=<s>] [hold=<s>]: stop, the saved disk back, a
            // new machine on a new attachment of <kind> restores the state; nil sets the attachment to nil before the
            // resume; reattach=s attaches <kind> s seconds after the resume; cycle=s sets nil s seconds after the resume
            // and attaches <kind> 2 s later; hold=s waits s seconds before the resume.
            let url = URL(filePath: words[1])
            let restoreKind = words[2]
            var options: [String: Double] = [:]
            for w in words.dropFirst(3) where w.contains("=") {
                let parts = w.split(separator: "=")
                options[String(parts[0])] = Double(parts[1])
            }
            let clock = ContinuousClock.now
            if vm.canStop { try await vm.stop() }
            say("stopped the old machine")
            let disk = bundle.appending(path: "disk.img").path
            if FileManager.default.fileExists(atPath: url.path + ".disk") {
                unlink(disk)
                let cloned = clonefile(url.path + ".disk", disk, 0)
                say("disk back from the save: \(cloned == 0 ? "cloned" : "failed errno \(errno)")")
            }
            let old = net?.description ?? "-"
            kind = restoreKind
            configuration = try makeConfiguration(newAttachment(restoreKind, newNetwork: words.contains("newnet")))
            vm = VZVirtualMachine(configuration: configuration)
            vm.delegate = self
            try await vm.restoreMachineStateFrom(url: url)
            say("restored, state \(vm.state.rawValue), attachment \(attachmentName)")
            if words.contains("nil") {
                device.attachment = nil
                say("attachment nil before the resume")
            }
            if let hold = options["hold"] {
                try? await Task.sleep(for: .seconds(hold))
            }
            try await vm.resume()
            say("resumed with attachment \(attachmentName)")
            if let after = options["reattach"] {
                try? await Task.sleep(for: .seconds(after))
                let a = newAttachment(restoreKind)
                device.attachment = a
                say("attached \(restoreKind) \(after) s after the resume; attachment now \(attachmentName)")
            }
            if let after = options["cycle"] {
                try? await Task.sleep(for: .seconds(after))
                device.attachment = nil
                say("cycle: attachment nil")
                try? await Task.sleep(for: .seconds(2))
                let a = newAttachment(restoreKind)
                device.attachment = a
                say("cycle: attached \(restoreKind); attachment now \(attachmentName)")
            }
            let elapsed = ContinuousClock.now - clock
            let after = await settle()
            return "restored and resumed in \(elapsed) with \(restoreKind); network was \(old), now \(net?.description ?? "-"); \(after)"
        case "state":
            return "state \(vm.state.rawValue)"
        case "quit":
            if vm.canStop { try await vm.stop() }
            relay?.stop()
            say("quit")
            exit(0)
        default:
            return "unknown command"
        }
    }

    func loop() async {
        let file = work.appending(path: "cmd")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        var done = 0
        while true {
            let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            if lines.count > done {
                for line in lines[done...] {
                    let id = line.split(separator: " ").first.map(String.init) ?? "?"
                    let command = line.split(separator: " ").dropFirst().joined(separator: " ")
                    say("CMD \(id) \(command)")
                    do {
                        say("DONE \(id) \(try await run(command))")
                    } catch {
                        say("FAIL \(id) \(error)")
                    }
                }
                done = lines.count
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        say("guest stopped")
        exit(0)
    }
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        say("stopped with error \(error)")
        exit(3)
    }
    nonisolated func virtualMachine(
        _ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice, attachmentWasDisconnectedWithError error: any Error
    ) {
        let attachment = networkDevice.attachment.map { String(describing: type(of: $0)) } ?? "nil"
        say("DELEGATE attachmentWasDisconnected: \(error); attachment now \(attachment)")
    }
}

// A guest of the probe's own on the framework's end of a relay, without a machine: DHCP and echoes through the pumps.
func relayCheck() {
    let net = Net()
    say("network: \(net.description)")
    Relay.classifying = true
    guard let relay = Relay(net: net) else { return }
    let fd = relay.fds[0]
    var c = Client()
    func receive(_ seconds: Double, _ match: (UnsafeRawBufferPointer) -> Bool) -> [UInt8]? {
        let end = Date().addingTimeInterval(seconds)
        var buffer = [UInt8](repeating: 0, count: 65_550)
        while Date() < end {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 100) > 0 else { continue }
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { continue }
            let frame = Array(buffer[0..<n])
            let hit = frame.withUnsafeBytes { b -> Bool in
                if b.count >= 42, u16(b, 12) == 0x0806, u16(b, 20) == 1, !c.ip.isEmpty, bytes(b, 38, 4) == c.ip {
                    let reply = c.eth(bytes(b, 6, 6), 0x0806, [0, 1, 8, 0, 6, 4, 0, 2] + c.mac + c.ip + bytes(b, 22, 10))
                    _ = reply.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
                }
                return match(b)
            }
            if hit { return frame }
        }
        return nil
    }
    func put(_ f: [UInt8]) { _ = f.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) } }
    let isDHCP: (UnsafeRawBufferPointer) -> Bool = { b in b.count > 282 && u16(b, 12) == 0x0800 && b[23] == 17 && u16(b, 36) == 68 }
    put(dhcpFrame(c, type: 1, xid: 7))
    guard let offer = receive(5, isDHCP) else {
        say("no offer through the relay")
        return
    }
    var server: [UInt8] = []
    offer.withUnsafeBytes { b in
        let p = 14 + Int(b[14] & 0xf) * 4 + 8
        c.ip = bytes(b, p + 16, 4)
        c.gatewayMAC = bytes(b, 6, 6)
        server = bytes(b, p + 20, 4)
    }
    put(dhcpFrame(c, type: 3, xid: 7, request: c.ip, server: server))
    _ = receive(5, isDHCP)
    say("lease \(v4(c.ip)) through the relay")
    for (target, id) in [(server, 1), ([1, 1, 1, 1] as [UInt8], 2)] {
        var icmp: [UInt8] = [8, 0, 0, 0] + be16(0x5339) + be16(id) + Array("s9-relay".utf8)
        let ck = checksum(icmp)
        icmp[2] = ck[0]
        icmp[3] = ck[1]
        put(c.eth(c.gatewayMAC, 0x0800, c.ipv4(c.ip, target, 1, icmp, id: id)))
        let got = receive(3, { b in b.count >= 42 && u16(b, 12) == 0x0800 && b[23] == 1 && b[34] == 0 && u16(b, 40) == id }) != nil
        say("echo to \(v4(target)) through the relay: \(got)")
    }
    usleep(300_000)
    say("toHost[\(relay.toHost.reset())] toGuest[\(relay.toGuest.reset())]")
    relay.stop()
}

// MARK: P2 and P3

let typeNames: [Int: String] = [1: "A", 2: "NS", 5: "CNAME", 6: "SOA", 16: "TXT", 28: "AAAA", 41: "OPT", 43: "DS", 46: "RRSIG", 48: "DNSKEY", 47: "NSEC", 50: "NSEC3", 65: "HTTPS"]

func readName(_ m: [UInt8], _ start: Int) -> (String, Int)? {
    var labels: [String] = []
    var i = start, end = -1, jumps = 0
    while i < m.count {
        let n = Int(m[i])
        if n == 0 { return (labels.joined(separator: ".") + ".", end < 0 ? i + 1 : end) }
        if n & 0xc0 == 0xc0 {
            guard i + 1 < m.count, jumps < 32 else { return nil }
            if end < 0 { end = i + 2 }
            i = (n & 0x3f) << 8 | Int(m[i + 1])
            jumps += 1
            continue
        }
        guard i + 1 + n <= m.count else { return nil }
        labels.append(String(decoding: m[(i + 1)..<(i + 1 + n)], as: UTF8.self))
        i += 1 + n
    }
    return nil
}

// A DNS message as one line: header bits, sections, and each record's name, type, TTL and a short rdata.
func describeMessage(_ m: [UInt8]) -> String {
    guard m.count >= 12 else { return "short message \(m.count) B" }
    let flags = Int(m[2]) << 8 | Int(m[3])
    let counts = (0..<4).map { Int(m[4 + 2 * $0]) << 8 | Int(m[5 + 2 * $0]) }
    var out = "\(m.count) B rcode=\(flags & 0xf) tc=\(flags >> 9 & 1) aa=\(flags >> 10 & 1) ra=\(flags >> 7 & 1) ad=\(flags >> 5 & 1) qd/an/ns/ar=\(counts.map { String($0) }.joined(separator: "/"))"
    var i = 12
    for _ in 0..<counts[0] {
        guard let question = readName(m, i) else { return out + " bad question" }
        i = question.1 + 4
    }
    for (section, count) in [("an", counts[1]), ("ns", counts[2]), ("ar", counts[3])] where count > 0 {
        var records: [String] = []
        for _ in 0..<count {
            guard let owner = readName(m, i), owner.1 + 10 <= m.count else { return out + " \(section)=[bad record]" }
            let (name, next) = owner
            let type = Int(m[next]) << 8 | Int(m[next + 1])
            let klass = Int(m[next + 2]) << 8 | Int(m[next + 3])
            let ttl = UInt32(m[next + 4]) << 24 | UInt32(m[next + 5]) << 16 | UInt32(m[next + 6]) << 8 | UInt32(m[next + 7])
            let length = Int(m[next + 8]) << 8 | Int(m[next + 9])
            let rdata = next + 10
            guard rdata + length <= m.count else { return out + " \(section)=[truncated record]" }
            let typeName = typeNames[type] ?? "T\(type)"
            var detail = ""
            switch type {
            case 1 where length == 4: detail = v4(Array(m[rdata..<rdata + 4]))
            case 28 where length == 16: detail = v6(Array(m[rdata..<rdata + 16]))
            case 5: detail = readName(m, rdata)?.0 ?? "?"
            case 46 where length >= 2: detail = "covers \(typeNames[Int(m[rdata]) << 8 | Int(m[rdata + 1])] ?? "?")"
            case 41: detail = "udp=\(klass) do=\(ttl >> 15 & 1) rdlen=\(length)"
            default: detail = "\(length) B"
            }
            records.append(type == 41 ? "OPT \(detail)" : "\(name) \(typeName) ttl=\(ttl) \(detail)")
            i = rdata + length
        }
        out += " \(section)=[\(records.joined(separator: "; "))]"
    }
    return out
}

// A guest of the probe's own, on a vmnet interface or on the framework's end of a relay: DHCP, ARP answers, UDP and
// one TCP connection at a time.
final class FakeGuest {
    var c = Client()
    var server: [UInt8] = []
    var dns: [UInt8] = []
    let write: ([UInt8]) -> Void
    let read: (Double) -> [[UInt8]]
    private var pending: [[UInt8]] = []

    init(write: @escaping ([UInt8]) -> Void, read: @escaping (Double) -> [[UInt8]]) {
        self.write = write
        self.read = read
    }

    func receive(_ seconds: Double, _ match: (UnsafeRawBufferPointer) -> Bool) -> [UInt8]? {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if pending.isEmpty { pending = read(0.05) }
            while !pending.isEmpty {
                let f = pending.removeFirst()
                let hit = f.withUnsafeBytes { b -> Bool in
                    if b.count >= 42, u16(b, 12) == 0x0806, u16(b, 20) == 1, !c.ip.isEmpty, bytes(b, 38, 4) == c.ip {
                        write(c.eth(bytes(b, 6, 6), 0x0806, [0, 1, 8, 0, 6, 4, 0, 2] + c.mac + c.ip + bytes(b, 22, 10)))
                    }
                    return match(b)
                }
                if hit { return f }
            }
        }
        return nil
    }

    func lease() -> Bool {
        let isDHCP: (UnsafeRawBufferPointer) -> Bool = { b in b.count > 282 && u16(b, 12) == 0x0800 && b[23] == 17 && u16(b, 36) == 68 }
        let xid = UInt32.random(in: 1...UInt32.max)
        write(dhcpFrame(c, type: 1, xid: xid))
        guard let offer = receive(5, isDHCP) else { return false }
        offer.withUnsafeBytes { b in
            let p = 14 + Int(b[14] & 0xf) * 4 + 8
            c.ip = bytes(b, p + 16, 4)
            c.gatewayMAC = bytes(b, 6, 6)
            var i = p + 240
            while i + 1 < b.count, b[i] != 255 {
                if b[i] == 0 {
                    i += 1
                    continue
                }
                if b[i] == 54 { server = bytes(b, i + 2, 4) }
                if b[i] == 6 { dns = bytes(b, i + 2, 4) }
                i += 2 + Int(b[i + 1])
            }
        }
        write(dhcpFrame(c, type: 3, xid: xid, request: c.ip, server: server))
        _ = receive(5, isDHCP)
        say("fake guest: lease \(v4(c.ip)) from \(v4(server)) at \(macString(c.gatewayMAC)), DNS \(v4(dns))")
        return true
    }

    func udpQuery(_ server: [UInt8], _ q: [UInt8], port: Int) -> [UInt8]? {
        let udp = be16(port) + be16(53) + be16(8 + q.count) + [0, 0] + q
        write(c.eth(c.gatewayMAC, 0x0800, c.ipv4(c.ip, server, 17, udp, id: port & 0xffff)))
        guard let f = receive(5, { b in b.count >= 42 && u16(b, 12) == 0x0800 && b[23] == 17 && u16(b, 34) == 53 && u16(b, 36) == port }) else { return nil }
        return f.withUnsafeBytes { b in
            let l4 = 14 + Int(b[14] & 0xf) * 4
            return Array(b[(l4 + 8)..<(14 + u16(b, 16))])
        }
    }
}

final class TinyTCP {
    let g: FakeGuest
    let dst: [UInt8]
    let dport: Int
    let sport: Int
    var snd = UInt32.random(in: 1...0x7fff_ffff)
    var rcv: UInt32 = 0
    var received: [UInt8] = []

    init(_ g: FakeGuest, to dst: [UInt8], port: Int, from sport: Int) {
        self.g = g
        self.dst = dst
        self.dport = port
        self.sport = sport
    }

    func segment(_ flags: UInt8, _ payload: [UInt8] = [], options: [UInt8] = []) -> [UInt8] {
        let offset = (20 + options.count) / 4
        var t = be16(sport) + be16(dport) + be32(snd) + be32(rcv) + [UInt8(offset << 4), flags] + be16(65535) + [0, 0, 0, 0] + options + payload
        let ck = checksum(t, sumBytes(g.c.ip + dst, UInt32(6) + UInt32(t.count)))
        t[16] = ck[0]
        t[17] = ck[1]
        return g.c.eth(g.c.gatewayMAC, 0x0800, g.c.ipv4(g.c.ip, dst, 6, t, id: Int.random(in: 1...65535)))
    }

    func isOurs(_ b: UnsafeRawBufferPointer) -> Bool {
        guard b.count >= 54, u16(b, 12) == 0x0800, b[23] == 6, bytes(b, 26, 4) == dst, bytes(b, 30, 4) == g.c.ip else { return false }
        let l4 = 14 + Int(b[14] & 0xf) * 4
        return b.count >= l4 + 20 && u16(b, l4) == dport && u16(b, l4 + 2) == sport
    }

    func parse(_ f: [UInt8]) -> (seq: UInt32, flags: UInt8, payload: [UInt8]) {
        f.withUnsafeBytes { b in
            let l4 = 14 + Int(b[14] & 0xf) * 4
            let dataOffset = Int(b[l4 + 12] >> 4) * 4
            let end = 14 + u16(b, 16)
            return (u32(b, l4 + 4), b[l4 + 13], Array(b[(l4 + dataOffset)..<end]))
        }
    }

    func connect(_ seconds: Double) -> String {
        g.write(segment(0x02, options: [2, 4, 0x05, 0xb4]))
        let end = Date().addingTimeInterval(seconds)
        var sent = 1
        while Date() < end {
            if let f = g.receive(1, isOurs) {
                let (seq, flags, _) = parse(f)
                if flags & 0x04 != 0 { return "reset" }
                if flags & 0x12 == 0x12 {
                    rcv = seq &+ 1
                    snd = snd &+ 1
                    g.write(segment(0x10))
                    return "ok after \(sent) SYN"
                }
            } else {
                g.write(segment(0x02, options: [2, 4, 0x05, 0xb4]))
                sent += 1
            }
        }
        return "timeout after \(sent) SYN"
    }

    func send(_ data: [UInt8]) {
        g.write(segment(0x18, data))
        snd = snd &+ UInt32(data.count)
    }

    func receive(_ seconds: Double, until done: ([UInt8]) -> Bool) -> String {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            guard let f = g.receive(end.timeIntervalSinceNow, isOurs) else { break }
            let (seq, flags, payload) = parse(f)
            if flags & 0x04 != 0 { return "reset" }
            if !payload.isEmpty {
                if seq == rcv {
                    received += payload
                    rcv = rcv &+ UInt32(payload.count)
                }
                g.write(segment(0x10))
            }
            if flags & 0x01 != 0, seq &+ UInt32(payload.count) == rcv {
                rcv = rcv &+ 1
                g.write(segment(0x10))
                return "fin"
            }
            if done(received) { return "done" }
        }
        return "timeout"
    }

    func close() { g.write(segment(0x14)) }
}

func errnoName(_ e: Int32) -> String { "errno \(e) \(String(cString: strerror(e)))" }

// One query from a socket of the Mac's own to <server>:53, as the worker's forwarder would send it.
func macQuery(_ server: [UInt8], tcp: Bool, boundTo index: UInt32?, name: String, type: Int, id: Int) -> String {
    let fd = socket(AF_INET, tcp ? SOCK_STREAM : SOCK_DGRAM, 0)
    defer { close(fd) }
    if var index {
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else { return "IP_BOUND_IF \(errnoName(errno))" }
    }
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(53).bigEndian
    withUnsafeMutableBytes(of: &a.sin_addr) { $0.copyBytes(from: server) }
    let q = dnsQuery(name, type: type, id: id)
    let start = Date()
    func ms() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
    var reply = [UInt8](repeating: 0, count: 65536)
    if tcp {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if r != 0 {
            guard errno == EINPROGRESS else { return "connect \(errnoName(errno)) at \(ms()) ms" }
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&p, 1, 3000) > 0 else { return "connect timed out at \(ms()) ms" }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
            guard error == 0 else { return "connect \(errnoName(error)) at \(ms()) ms" }
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        let message = be16(q.count) + q
        guard Darwin.send(fd, message, message.count, 0) == message.count else { return "send \(errnoName(errno)) at \(ms()) ms" }
        var got = 0
        while got < 2 || got < 2 + (Int(reply[0]) << 8 | Int(reply[1])) {
            let n = reply.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, 65536 - got, 0) }
            guard n > 0 else { return "recv \(n == 0 ? "closed" : errnoName(errno)) at \(ms()) ms after \(got) B" }
            got += n
        }
        return "served over TCP in \(ms()) ms: \(describeMessage(Array(reply[2..<(2 + (Int(reply[0]) << 8 | Int(reply[1])))])))"
    }
    let sent = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, q, q.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard sent == q.count else { return "sendto \(errnoName(errno)) at \(ms()) ms" }
    let n = recv(fd, &reply, reply.count, 0)
    guard n > 0 else { return "recv \(errnoName(errno)) at \(ms()) ms" }
    return "served over UDP in \(ms()) ms: \(describeMessage(Array(reply[0..<n])))"
}

func shell(_ path: String, _ arguments: [String]) -> String {
    let p = Process()
    p.executableURL = URL(filePath: path)
    p.arguments = arguments
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try? p.run()
    p.waitUntilExit()
    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

func firewallState() -> String {
    shell("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate", "--getstealthmode", "--getallowsigned"])
        .replacingOccurrences(of: "\n", with: " | ")
}

let fidelityQueries: [(name: String, type: Int, edns: Int?, dnssecOK: Bool)] = [
    ("www.microsoft.com", 1, nil, false), ("www.apple.com", 1, nil, false),
    ("iana.org", 1, 1232, true), ("iana.org", 48, 1232, true), ("cloudflare.com", 1, 1232, true),
    ("google.com", 16, nil, false), ("google.com", 16, 512, false), ("google.com", 16, 1232, false),
    ("microsoft.com", 16, nil, false), ("microsoft.com", 16, 512, false), ("microsoft.com", 16, 1232, false), ("microsoft.com", 16, 4096, false),
    ("salesforce.com", 16, 1232, false), ("spotify.com", 16, 1232, false), ("atlassian.com", 16, 4096, true),
    ("sf05-nx-\(UInt32.random(in: 0...UInt32.max)).iana.org", 1, nil, false), ("iana.org", 99, nil, false),
]
let tcpQueries: [(name: String, type: Int, edns: Int?, dnssecOK: Bool)] = [
    ("www.microsoft.com", 1, nil, false), ("iana.org", 1, 1232, true), ("google.com", 16, nil, false),
    ("apple.com", 16, nil, false), ("spotify.com", 16, nil, false), ("salesforce.com", 16, nil, false),
    ("microsoft.com", 16, nil, false), ("microsoft.com", 16, 65535, true), ("cisco.com", 16, nil, false),
    ("atlassian.com", 16, nil, false), ("atlassian.com", 16, 65535, true),
]

// P2: the Mac's own sockets to the gateway's port 53, plain and bound to the bridge, round after round while the
// owner answers a Local Network alert; then the proxy's answers to a vmnet interface over UDP and TCP.
func dnsCheck(rounds: Int, interval: Double) {
    say("firewall: \(firewallState())")
    let net = Net()
    say("network: \(net.description)")
    guard let iface = Iface.start(net, offloads: false) else { return }
    defer { iface.stop() }
    let g = FakeGuest(write: { _ = iface.write([$0]) }, read: { _ in
        let frames = iface.read()
        if frames.isEmpty { usleep(5000) }
        return frames
    })
    guard g.lease() else {
        say("no lease")
        return
    }
    let gateway = g.server
    let bridge = interfaceHolding(gateway) ?? "?"
    let index = if_nametoindex(bridge)
    say("gateway \(v4(gateway)) on \(bridge) (index \(index)), MAC \(linkAddress(bridge).map(macString) ?? "-"); DHCP DNS \(v4(g.dns))")
    var servedRounds = 0, answeredRounds = 0
    for round in 1...rounds {
        var served = 0
        for (tcp, bound) in [(false, false), (false, true), (true, false), (true, true)] {
            let r = macQuery(gateway, tcp: tcp, boundTo: bound ? index : nil, name: "example.org", type: 1, id: 100 * round + (tcp ? 2 : 0) + (bound ? 1 : 0))
            if r.hasPrefix("served") { served += 1 }
            say("round \(round) Mac socket \(tcp ? "TCP" : "UDP")\(bound ? " IP_BOUND_IF \(bridge)" : " plain"): \(r)")
        }
        servedRounds = served == 4 ? servedRounds + 1 : 0
        if servedRounds >= 2 || round == rounds { break }
        // Once the owner has written what the alert did, four more rounds show the state after it.
        let answer = ProcessInfo.processInfo.environment["SF05_ANSWER"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        if answer.contains("P2 alert") {
            answeredRounds += 1
            if answeredRounds > 4 { break }
        }
        _ = g.receive(interval, { _ in false })
    }
    for (i, name) in ["microsoft.com", "atlassian.com"].enumerated() {
        say("Mac socket TCP IP_BOUND_IF \(bridge) TXT \(name): \(macQuery(gateway, tcp: true, boundTo: index, name: name, type: 16, id: 900 + i))")
    }
    for (i, q) in fidelityQueries.enumerated() {
        let reply = g.udpQuery(gateway, dnsQuery(q.name, type: q.type, id: 2000 + i, edns: q.edns, dnssecOK: q.dnssecOK), port: 54000 + i)
        say("proxy UDP \(q.name) \(typeNames[q.type] ?? "T\(q.type)") edns=\(q.edns.map(String.init) ?? "none") do=\(q.dnssecOK): \(reply.map(describeMessage) ?? "no answer in 5 s")")
    }
    for (i, q) in tcpQueries.enumerated() {
        let t = TinyTCP(g, to: gateway, port: 53, from: 41000 + i)
        let connected = t.connect(5)
        guard connected.hasPrefix("ok") else {
            say("proxy TCP \(q.name) \(typeNames[q.type] ?? "?"): connect \(connected)")
            continue
        }
        let query = dnsQuery(q.name, type: q.type, id: 3000 + i, edns: q.edns, dnssecOK: q.dnssecOK)
        t.send(be16(query.count) + query)
        let ended = t.receive(10) { r in r.count >= 2 && r.count >= 2 + (Int(r[0]) << 8 | Int(r[1])) }
        let r = t.received
        let message = r.count >= 2 ? Array(r[2..<min(r.count, 2 + (Int(r[0]) << 8 | Int(r[1])))]) : []
        say("proxy TCP \(q.name) \(typeNames[q.type] ?? "?") edns=\(q.edns.map(String.init) ?? "none") do=\(q.dnssecOK): \(ended), \(r.count) B on the stream: \(describeMessage(message))")
        t.close()
    }
    say("dns-check done")
}

// P3: a TCP flow of a guest of the probe's own to 203.0.113.80:80, through the relay's divert to a listener of this
// process on the network's host address, round after round while the owner answers a firewall prompt.
func divertCheck(label: String, rounds: Int, interval: Double) {
    say("divert-check \(label); firewall: \(firewallState())")
    let net = Net()
    say("network: \(net.description)")
    guard let relay = Relay(net: net) else { return }
    defer { relay.stop() }
    let fd = relay.fds[0]
    let g = FakeGuest(write: { f in _ = f.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) } }, read: { seconds in
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, Int32(seconds * 1000)) > 0 else { return [] }
        var out: [[UInt8]] = []
        var buffer = [UInt8](repeating: 0, count: 65_550)
        while true {
            let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            if n <= 0 { break }
            out.append(Array(buffer[0..<n]))
        }
        return out
    })
    guard g.lease() else {
        say("no lease through the relay")
        return
    }
    let host = g.server
    say("network's host address \(v4(host)) on \(interfaceHolding(host) ?? "?")")
    let port = 47980
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    var on: Int32 = 1
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(port).bigEndian
    withUnsafeMutableBytes(of: &a.sin_addr) { $0.copyBytes(from: host) }
    let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    let listening = Darwin.listen(listener, 16)
    say("listener on \(v4(host)):\(port): bind \(bound == 0 ? "ok" : errnoName(errno)), listen \(listening == 0 ? "ok" : errnoName(errno))")
    let accepted = Counters()
    Thread {
        while true {
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &length) } }
            guard client >= 0 else { return }
            let address = withUnsafeBytes(of: peer.sin_addr) { Array($0) }
            say("listener accepted \(v4(address)):\(UInt16(bigEndian: peer.sin_port))")
            accepted.lock.lock()
            accepted.frames += 1
            accepted.lock.unlock()
            var request = [UInt8](repeating: 0, count: 4096)
            let n = recv(client, &request, request.count, 0)
            let reply = Array("HTTP/1.0 200 OK\r\nContent-Length: 9\r\n\r\ndivert-ok".utf8)
            _ = Darwin.send(client, reply, reply.count, 0)
            say("listener read \(n) B, answered")
            close(client)
        }
    }.start()
    Relay.divert = Divert(original: [203, 0, 113, 80], originalPort: 80, host: host, hostPort: port)
    var passed = 0
    for round in 1...rounds {
        let t = TinyTCP(g, to: [203, 0, 113, 80], port: 80, from: 42000 + round)
        let connected = t.connect(5)
        var result = "connect \(connected)"
        if connected.hasPrefix("ok") {
            t.send(Array("GET / HTTP/1.0\r\nHost: sf05-divert\r\n\r\n".utf8))
            let ended = t.receive(10) { String(decoding: $0, as: UTF8.self).contains("divert-ok") }
            let text = String(decoding: t.received, as: UTF8.self)
            result += ", \(ended), \(t.received.count) B, \(text.contains("divert-ok") ? "answer from the listener" : "no answer")"
            if text.contains("divert-ok") { passed += 1 }
            t.close()
        }
        say("round \(round): \(result); firewall: \(firewallState())")
        if passed >= 2 || round == rounds { break }
        _ = g.receive(interval, { _ in false })
    }
    accepted.lock.lock()
    say("divert-check \(label) done: \(passed) rounds answered, \(accepted.frames) accepted")
    accepted.lock.unlock()
    Relay.divert = nil
    close(listener)
}

// MARK: main

let arguments = CommandLine.arguments
switch arguments.count > 1 ? arguments[1] : "" {
case "vmnet-check":
    vmnetCheck()
case "relay-check":
    relayCheck()
case "cpu":
    var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
    var info = host_cpu_load_info_data_t()
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &size) }
    }
    print("\(info.cpu_ticks.0) \(info.cpu_ticks.1) \(info.cpu_ticks.2) \(info.cpu_ticks.3)")
case "vm":
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let bundle = URL(filePath: arguments[2]), work = URL(filePath: arguments[3]), kind = arguments[4]
    Task { @MainActor in
        do {
            let h = try Harness(bundle: bundle, work: work)
            if arguments.count > 5 { h.mtu = Int(arguments[5]) ?? 1500 }
            if arguments.count > 6 { Relay.offloads = arguments[6] }
            try await h.boot(kind)
            await h.loop()
        } catch {
            say("failed: \(error)")
            exit(2)
        }
    }
    app.run()
case "macs":
    // The design's MAC source (ADR-0086 decision 10): what getifaddrs gives for each bridge, in this process.
    let report = "getifaddrs AF_LINK: \(bridgesReport())"
    print(report)
    if arguments.count > 2 { try? (report + "\n").write(toFile: arguments[2], atomically: true, encoding: .utf8) }
case "dns-check", "divert-check":
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Thread {
        if arguments[1] == "dns-check" {
            dnsCheck(rounds: arguments.count > 2 ? Int(arguments[2]) ?? 1 : 1, interval: 15)
        } else {
            divertCheck(label: arguments.count > 2 ? arguments[2] : "-", rounds: arguments.count > 3 ? Int(arguments[3]) ?? 1 : 1, interval: 10)
        }
        exit(0)
    }.start()
    app.run()
default:
    print("usage: sf05 vmnet-check | relay-check | cpu | dns-check [rounds] | divert-check <label> [rounds] | vm <bundle> <work dir> <nat|vmnet|relay> [mtu] [none|csum|csum+tso]")
    exit(2)
}
