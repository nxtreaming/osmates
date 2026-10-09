import Foundation
import vmnet
import Darwin

func log(_ s: String) { FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!) }

let tcpPort = UInt16(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "0") ?? 0
let udpPort = tcpPort &+ 1
nonisolated(unsafe) var sessionPort: UInt16 = UInt16(41000 + Int.random(in: 0..<1000) * 10)

var status = vmnet_return_t.VMNET_SUCCESS
guard let conf = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status) else { fatalError("conf \(status)") }
guard let network = vmnet_network_create(conf, &status) else { fatalError("network \(status)") }

struct Started { var ref: interface_ref; var maxPacket: Int; var params: [String] }

func start(_ keys: [(String, Bool)]) -> (vmnet_return_t, Started?) {
    let desc = xpc_dictionary_create(nil, nil, 0)
    xpc_dictionary_set_bool(desc, vmnet_allocate_mac_address_key, false)
    for (k, v) in keys { xpc_dictionary_set_bool(desc, k, v) }
    let sem = DispatchSemaphore(value: 0)
    var st = vmnet_return_t.VMNET_FAILURE
    var maxp = 0
    var names: [String] = []
    let q = DispatchQueue(label: "probe")
    let ref = vmnet_interface_start_with_network(network, desc, q) { s, p in
        st = s
        if let p {
            maxp = Int(xpc_dictionary_get_uint64(p, vmnet_max_packet_size_key))
            xpc_dictionary_apply(p) { key, value in
                let k = String(cString: key)
                var v = ""
                if xpc_get_type(value) == XPC_TYPE_UINT64 { v = "\(xpc_uint64_get_value(value))" }
                else if xpc_get_type(value) == XPC_TYPE_BOOL { v = "\(xpc_bool_get_value(value))" }
                else if xpc_get_type(value) == XPC_TYPE_STRING { v = String(cString: xpc_string_get_string_ptr(value)!) }
                else { v = "?" }
                names.append("\(k)=\(v)")
                return true
            }
        }
        sem.signal()
    }
    guard let ref else { return (.VMNET_FAILURE, nil) }
    sem.wait()
    if st != .VMNET_SUCCESS { return (st, nil) }
    return (st, Started(ref: ref, maxPacket: maxp, params: names.sorted()))
}

func stop(_ ref: interface_ref) {
    let sem = DispatchSemaphore(value: 0)
    if vmnet_stop_interface(ref, DispatchQueue.global(), { _ in sem.signal() }) == .VMNET_SUCCESS { sem.wait() }
}

let virtio = String(cString: vmnet_enable_virtio_header_key)
let tso = String(cString: vmnet_enable_tso_key)
let csum = String(cString: vmnet_enable_checksum_offload_key)

let variants: [(String, [(String, Bool)])] = [
    ("none", []),
    ("virtio", [(virtio, true)]),
    ("virtio+tso", [(virtio, true), (tso, true)]),
    ("csum", [(csum, true)]),
    ("csum+tso", [(csum, true), (tso, true)]),
    ("tso", [(tso, true)]),
    ("virtio+csum", [(virtio, true), (csum, true)]),
]
for (name, keys) in variants {
    let (st, s) = start(keys)
    log("start \(name): status=\(st.rawValue) maxPacket=\(s?.maxPacket ?? -1) params=\(s?.params ?? [])")
    if let s { stop(s.ref) }
}

let mac: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]
func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
func rd16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) << 8 | UInt16(b[o + 1]) }
func rdle16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
func rd32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(rd16(b, o)) << 16 | UInt32(rd16(b, o + 2)) }
func sum(_ b: ArraySlice<UInt8>, _ initial: UInt32 = 0) -> UInt32 {
    var s = initial
    var i = b.startIndex
    while i + 1 < b.endIndex { s += UInt32(b[i]) << 8 | UInt32(b[i + 1]); i += 2 }
    if i < b.endIndex { s += UInt32(b[i]) << 8 }
    return s
}
func fold(_ s: UInt32) -> UInt16 { var s = s; while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }; return UInt16(s) }
func csum16(_ b: ArraySlice<UInt8>, _ initial: UInt32 = 0) -> UInt16 { ~fold(sum(b, initial)) }
func pseudo(_ src: [UInt8], _ dst: [UInt8], _ proto: UInt8, _ len: Int) -> UInt32 {
    sum(src[...]) + sum(dst[...]) + UInt32(proto) + UInt32(len)
}
func ipv4(_ src: [UInt8], _ dst: [UInt8], _ proto: UInt8, _ payload: [UInt8], id: UInt16, fillCsum: Bool = true) -> [UInt8] {
    var h: [UInt8] = [0x45, 0] + be16(UInt16(20 + payload.count)) + be16(id) + [0x40, 0, 64, proto, 0, 0] + src + dst
    if fillCsum { let c = csum16(h[...]); h[10] = UInt8(c >> 8); h[11] = UInt8(c & 0xff) }
    return h + payload
}
func eth(_ dst: [UInt8], _ type: UInt16, _ payload: [UInt8]) -> [UInt8] { dst + mac + be16(type) + payload }
// virtio_net_hdr with num_buffers (12 bytes)
func vhdr(flags: UInt8 = 0, gso: UInt8 = 0, hdrLen: UInt16 = 0, gsoSize: UInt16 = 0, cStart: UInt16 = 0, cOff: UInt16 = 0) -> [UInt8] {
    [flags, gso] + le16(hdrLen) + le16(gsoSize) + le16(cStart) + le16(cOff) + le16(0)
}
func describeHeader(_ b: [UInt8]) -> String {
    "hdr flags=\(b[0]) gso=\(b[1]) hdr_len=\(rdle16(b, 2)) gso_size=\(rdle16(b, 4)) csum_start=\(rdle16(b, 6)) csum_off=\(rdle16(b, 8)) nbuf=\(rdle16(b, 10))"
}
func describeFrame(_ f: [UInt8]) -> String {
    guard f.count >= 34, rd16(f, 12) == 0x0800 else { return "len=\(f.count) type=\(f.count >= 14 ? String(rd16(f, 12), radix: 16) : "?")" }
    let ihl = Int(f[14] & 0xf) * 4
    let total = Int(rd16(f, 16))
    let ipOK = csum16(f[14..<(14 + ihl)]) == 0
    let proto = f[23]
    let src = Array(f[26..<30]), dst = Array(f[30..<34])
    let l4 = 14 + ihl
    let l4len = total - ihl
    var l4s = ""
    if (proto == 6 || proto == 17) && f.count >= 14 + total {
        let full = csum16(f[l4..<(14 + total)], pseudo(src, dst, proto, l4len))
        let field = proto == 6 ? rd16(f, l4 + 16) : rd16(f, l4 + 6)
        let pseudoOnly = fold(pseudo(src, dst, proto, l4len))
        l4s = " l4=\(proto == 6 ? "tcp" : "udp") field=\(String(field, radix: 16)) complete=\(full == 0 || (proto == 17 && field == 0)) pseudoSeed=\(field == pseudoOnly)"
        if proto == 6 { l4s += " seq=\(rd32(f, l4 + 4)) flags=\(String(f[l4 + 13], radix: 16)) payload=\(l4len - Int(f[l4 + 12] >> 4) * 4)" }
    }
    return "len=\(f.count) ipTotal=\(total) ipCsumOK=\(ipOK)\(l4s)"
}

nonisolated(unsafe) var myIP: [UInt8] = []
final class Link {
    let ref: interface_ref
    let max: Int
    let header: Bool
    init(_ s: Started, header: Bool) { ref = s.ref; max = s.maxPacket + (header ? 12 : 0); self.header = header }
    func write(_ frames: [[UInt8]]) -> (vmnet_return_t, Int32) {
        var bufs = frames.map { f -> UnsafeMutableRawPointer in
            let p = UnsafeMutableRawPointer.allocate(byteCount: f.count, alignment: 16)
            f.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: f.count) }
            return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        let iov = UnsafeMutablePointer<iovec>.allocate(capacity: frames.count)
        let pk = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: frames.count)
        defer { iov.deallocate(); pk.deallocate() }
        for i in frames.indices {
            iov[i] = iovec(iov_base: bufs[i], iov_len: frames[i].count)
            pk[i] = vmpktdesc(vm_pkt_size: frames[i].count, vm_pkt_iov: iov + i, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var n = Int32(frames.count)
        let st = vmnet_write(ref, pk, &n)
        bufs = []
        return (st, n)
    }
    func read() -> [[UInt8]] {
        let count = 32
        let bufs = (0..<count).map { _ in UnsafeMutableRawPointer.allocate(byteCount: max, alignment: 16) }
        defer { bufs.forEach { $0.deallocate() } }
        let iov = UnsafeMutablePointer<iovec>.allocate(capacity: count)
        let pk = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: count)
        defer { iov.deallocate(); pk.deallocate() }
        for i in 0..<count {
            iov[i] = iovec(iov_base: bufs[i], iov_len: max)
            pk[i] = vmpktdesc(vm_pkt_size: max, vm_pkt_iov: iov + i, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var n = Int32(count)
        guard vmnet_read(ref, pk, &n) == .VMNET_SUCCESS else { return [] }
        return (0..<Int(n)).map { Array(UnsafeRawBufferPointer(start: bufs[$0], count: pk[$0].vm_pkt_size)) }
    }
    func await_(_ seconds: Double, quiet: Bool = false, _ match: ([UInt8]) -> Bool) -> [[UInt8]] {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            let fs = read()
            var hits: [[UInt8]] = []
            for raw in fs {
                let f = header ? Array(raw[12...]) : raw
                if !quiet { log("  rx " + (header ? describeHeader(raw) + " " : "") + describeFrame(f)) }
                if f.count >= 42, rd16(f, 12) == 0x0806, rd16(f, 20) == 1, !myIP.isEmpty, Array(f[38..<42]) == myIP {
                    let reply = eth(Array(f[6..<12]), 0x0806, [0, 1, 8, 0, 6, 4, 0, 2] + mac + myIP + Array(f[22..<28]) + Array(f[28..<32]))
                    log("  arp reply")
                    send(reply)
                }
                if match(f) { hits.append(raw) }
            }
            if !hits.isEmpty { return hits }
            if fs.isEmpty { usleep(10_000) }
        }
        return []
    }
    func send(_ f: [UInt8], _ h: [UInt8]? = nil) {
        let frame = header ? (h ?? vhdr()) + f : f
        let (st, n) = write([frame])
        log("  tx len=\(f.count) status=\(st.rawValue) n=\(n)" + (header ? " " + describeHeader(h ?? vhdr()) : ""))
    }
}

func dhcp(_ type: UInt8, xid: UInt32, request: [UInt8]? = nil, server: [UInt8]? = nil) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 236)
    b[0] = 1; b[1] = 1; b[2] = 6
    b.replaceSubrange(4..<8, with: be32(xid))
    b[10] = 0x80
    b.replaceSubrange(28..<34, with: mac)
    b += [99, 130, 83, 99, 53, 1, type]
    if let request { b += [50, 4] + request }
    if let server { b += [54, 4] + server }
    b += [55, 3, 1, 3, 6, 255]
    while b.count < 300 { b.append(0) }
    let udp = be16(68) + be16(67) + be16(UInt16(8 + b.count)) + [0, 0] + b
    return eth([0xff, 0xff, 0xff, 0xff, 0xff, 0xff], 0x0800, ipv4([0, 0, 0, 0], [255, 255, 255, 255], 17, udp, id: 1))
}

func runSession(_ name: String, _ keys: [(String, Bool)], header: Bool) {
    sessionPort += 2
    log("== session \(name)")
    let (st, s) = start(keys)
    guard let s else { log("  start failed \(st.rawValue)"); return }
    let link = Link(s, header: header)
    defer { stop(s.ref) }
    let xid: UInt32 = 0x1234_5678
    link.send(dhcp(1, xid: xid))
    let isDHCPReply: ([UInt8]) -> Bool = { f in f.count > 42 && rd16(f, 12) == 0x0800 && f[23] == 17 && rd16(f, 36) == 68 }
    guard let offerRaw = link.await_(5, isDHCPReply).first else { log("  no offer"); return }
    let offer = header ? Array(offerRaw[12...]) : offerRaw
    let gwMAC = Array(offer[6..<12])
    let ihl = Int(offer[14] & 0xf) * 4
    let bootp = 14 + ihl + 8
    let yiaddr = Array(offer[(bootp + 16)..<(bootp + 20)])
    var serverID: [UInt8] = []
    var i = bootp + 240
    while i < offer.count, offer[i] != 255 {
        if offer[i] == 0 { i += 1; continue }
        let len = Int(offer[i + 1])
        if offer[i] == 54 { serverID = Array(offer[(i + 2)..<(i + 2 + len)]) }
        i += 2 + len
    }
    log("  offer yiaddr=\(yiaddr) server=\(serverID) gwMAC=\(gwMAC.map { String($0, radix: 16) })")
    link.send(dhcp(3, xid: xid, request: yiaddr, server: serverID))
    _ = link.await_(5, isDHCPReply)
    myIP = yiaddr

    // UDP to the host's echo server, first with only the pseudo-header sum in the checksum field, then complete.
    let isEcho: ([UInt8]) -> Bool = { f in f.count > 42 && rd16(f, 12) == 0x0800 && f[23] == 17 && rd16(f, 34) == udpPort }
    for partial in [true, false] {
        let q = Array("probe-\(name)-\(partial)".utf8)
        var udp = be16(40000) + be16(udpPort) + be16(UInt16(8 + q.count)) + [0, 0] + q
        let c = partial ? fold(pseudo(yiaddr, serverID, 17, udp.count)) : csum16(udp[...], pseudo(yiaddr, serverID, 17, udp.count))
        udp[6] = UInt8(c >> 8); udp[7] = UInt8(c & 0xff)
        log("  udp echo, partial checksum \(partial)")
        link.send(eth(gwMAC, 0x0800, ipv4(yiaddr, serverID, 17, udp, id: partial ? 2 : 3)), partial ? vhdr(flags: 1, cStart: 34, cOff: 6) : vhdr())
        log("  udp echoed: \(!link.await_(2, isEcho).isEmpty)")
    }

    func tcpTest(mss: UInt16, lport: UInt16) {
        log("  -- tcp mss \(mss) port \(lport)")
        var mySeq: UInt32 = 1000
        func tcp(_ flags: UInt8, seq: UInt32, ack: UInt32, payload: [UInt8] = [], options: [UInt8] = [], partial: Bool) -> [UInt8] {
            let off = UInt8((20 + options.count) / 4) << 4
            var t = be16(lport) + be16(tcpPort) + be32(seq) + be32(ack) + [off, flags] + be16(65535) + [0, 0, 0, 0] + options + payload
            let c = partial ? fold(pseudo(yiaddr, serverID, 6, t.count)) : csum16(t[...], pseudo(yiaddr, serverID, 6, t.count))
            t[16] = UInt8(c >> 8); t[17] = UInt8(c & 0xff)
            return eth(gwMAC, 0x0800, ipv4(yiaddr, serverID, 6, t, id: UInt16(truncatingIfNeeded: seq)))
        }
        let isTCP: ([UInt8]) -> Bool = { f in f.count >= 54 && rd16(f, 12) == 0x0800 && f[23] == 6 && rd16(f, 36) == lport }
        link.send(tcp(0x02, seq: mySeq, ack: 0, options: [2, 4] + be16(mss), partial: false))
        guard let synack = link.await_(3, isTCP).first.map({ header ? Array($0[12...]) : $0 }) else { log("  no synack"); return }
        let isn = rd32(synack, 38)
        var theirNext = isn &+ 1
        mySeq += 1
        link.send(tcp(0x10, seq: mySeq, ack: theirNext, partial: false))
        let big = [UInt8](repeating: 0x41, count: 20000)
        let bigFrame = tcp(0x18, seq: mySeq, ack: theirNext, payload: big, partial: true)
        log("  tx frame of \(bigFrame.count) bytes, gso_size \(mss)")
        link.send(bigFrame, vhdr(flags: 1, gso: 1, hdrLen: 54, gsoSize: mss, cStart: 34, cOff: 16))
        mySeq += UInt32(big.count)
        let end = Date().addingTimeInterval(3)
        var frames = 0
        var sizes: [Int: Int] = [:]
        while Date() < end {
            let got = link.await_(0.2, quiet: frames > 6, isTCP)
            for raw in got {
                let f = header ? Array(raw[12...]) : raw
                frames += 1
                let ihl2 = Int(f[14] & 0xf) * 4
                let total = Int(rd16(f, 16))
                let dataLen = total - ihl2 - Int(f[14 + ihl2 + 12] >> 4) * 4
                sizes[dataLen, default: 0] += 1
                let seq = rd32(f, 14 + ihl2 + 4)
                if dataLen > 0 && seq == theirNext { theirNext = seq &+ UInt32(dataLen) }
            }
            if !got.isEmpty { link.send(tcp(0x10, seq: mySeq, ack: theirNext, partial: false)) }
        }
        log("  tcp rx frames=\(frames) bytes acked=\(theirNext &- isn &- 1) payload sizes=\(sizes.sorted { $0.key < $1.key })")
        link.send(tcp(0x04, seq: mySeq, ack: theirNext, partial: false))
    }
    guard tcpPort != 0 else { return }
    tcpTest(mss: 536, lport: sessionPort)
    tcpTest(mss: 1460, lport: sessionPort + 1)
}

runSession("virtio", [(virtio, true)], header: true)
runSession("virtio+tso", [(virtio, true), (tso, true)], header: true)
runSession("csum", [(csum, true)], header: false)
runSession("csum+tso", [(csum, true), (tso, true)], header: false)
runSession("none", [], header: false)
