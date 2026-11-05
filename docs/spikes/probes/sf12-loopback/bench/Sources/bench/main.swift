// P4: median ns a frame through the filter's guest side over 5 runs, by traffic kind and mode.
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesEgress

struct Silent: NameResolving {
    func resolve(_ name: DomainName, type: UInt16, answer: @escaping @Sendable (NameResolution) -> Void) {}
}

final class Upstream: @unchecked Sendable {
    var waiting: [[UInt8]] = []
    var link: FrameLink {
        FrameLink(
            maximumFrameSize: 65550, write: { _ in },
            read: { [self] buffers in
                var lengths: [Int] = []
                while !waiting.isEmpty, lengths.count < buffers.count {
                    let frame = waiting.removeFirst()
                    frame.withUnsafeBytes { buffers[lengths.count].copyMemory(from: $0) }
                    lengths.append(frame.count)
                }
                return lengths
            }, onReadable: { _ in }, stop: {})
    }
}

let guestMAC: [UInt8] = [2, 0, 0, 0, 0, 5]
let macMAC: [UInt8] = [0xD2, 0x11, 0xE5, 0x21, 0xED, 0x65]

func checksum(_ bytes: ArraySlice<UInt8>) -> UInt16 {
    var sum: UInt32 = 0
    var index = bytes.startIndex
    while index + 1 < bytes.endIndex {
        sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
        index += 2
    }
    if index < bytes.endIndex { sum += UInt32(bytes[index]) << 8 }
    while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
    return ~UInt16(sum)
}

func ipv4(_ source: [UInt8], _ destination: [UInt8], protocolNumber: UInt8, _ payload: [UInt8]) -> [UInt8] {
    var header: [UInt8] = [0x45, 0, UInt8((20 + payload.count) >> 8), UInt8((20 + payload.count) & 0xFF), 0, 1, 0, 0, 64]
    header += [protocolNumber, 0, 0] + source + destination
    let sum = checksum(header[...])
    header[10] = UInt8(sum >> 8)
    header[11] = UInt8(sum & 0xFF)
    return macMAC + guestMAC + [8, 0] + header + payload
}

func tcp(_ sourcePort: UInt16, _ port: UInt16, flags: UInt8, payload: Int) -> [UInt8] {
    [UInt8(sourcePort >> 8), UInt8(sourcePort & 0xFF), UInt8(port >> 8), UInt8(port & 0xFF), 0, 0, 3, 0xE8, 0, 0, 0, 0]
        + [0x50, flags, 0xFF, 0xFF, 0, 0, 0, 0] + [UInt8](repeating: 0x41, count: payload)
}

func udp(_ sourcePort: UInt16, _ port: UInt16) -> [UInt8] {
    [UInt8(sourcePort >> 8), UInt8(sourcePort & 0xFF), UInt8(port >> 8), UInt8(port & 0xFF), 0, 12, 0, 0, 1, 2, 3, 4]
}

let lease: [UInt8] = [192, 168, 65, 2]
let gateway: [UInt8] = [192, 168, 65, 1]
let remote: [UInt8] = [93, 184, 215, 14]
let guest6: [UInt8] = [0xFD, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 5]
let remote6: [UInt8] = [0x26, 0x06, 0x28, 0, 0x02, 0x1F, 0xCB, 0x07, 0, 0, 0, 0, 0, 0, 0, 1]

func dhcpAck() -> [UInt8] {
    var message = [UInt8](repeating: 0, count: 240)
    message[0] = 2
    message[1] = 1
    message[2] = 6
    message.replaceSubrange(16..<20, with: lease)
    message.replaceSubrange(28..<34, with: guestMAC)
    message.replaceSubrange(236..<240, with: [0x63, 0x82, 0x53, 0x63])
    message += [53, 1, 5, 255]
    let datagram = [0, 67, 0, 68, UInt8((8 + message.count) >> 8), UInt8((8 + message.count) & 0xFF), 0, 0] + message
    var header: [UInt8] = [0x45, 0, UInt8((20 + datagram.count) >> 8), UInt8((20 + datagram.count) & 0xFF), 0, 1, 0, 0]
    header += [64, 17, 0, 0] + gateway + [255, 255, 255, 255]
    return [UInt8](repeating: 0xFF, count: 6) + macMAC + [8, 0] + header + datagram
}

func laterFragment() -> [UInt8] {
    let fragment: [UInt8] = [17, 0, 0x05, 0x00, 0, 0, 0, 7]
    let payload = fragment + [UInt8](repeating: 0x42, count: 1400)
    var frame = macMAC + guestMAC + [0x86, 0xDD, 0x60, 0, 0, 0, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
    frame += [44, 64] + guest6 + remote6 + payload
    return frame
}

// The port holds its filter weakly, as a worker's does, so the caller keeps the filter.
func makeFilter(_ policy: EgressPolicy) -> (FrameLink, Upstream, EgressFilter) {
    let filter = EgressFilter(machine: VirtualMachineID(), resolver: Silent(), listens: false)
    filter.apply(policy)
    let upstream = Upstream()
    #if SF12
        let interfaces = ["lo0 127.0.0.1/8", "lo0 ::1/128", "bridge100 192.168.65.1/24", "en0 192.168.50.54/24"]
            .compactMap { line -> HostInterfaceRange? in
                let parts = line.split(separator: " ")
                return HostInterfaceRange(interface: String(parts[0]), String(parts[1]), isLoopback: parts[0] == "lo0")
            }
        let network = EgressFilter.Network(
            guestMAC: MACAddress("02:00:00:00:00:05")!, gateway: IPv4Address("192.168.65.1"),
            subnet: IPv4Subnet("192.168.65.0/24"), gatewayIPv6: IPv6Address("fd00:0:0:1::1"),
            ipv6Prefix: IPRange("fd00:0:0:1::/64"),
            hostRead: HostAddressRead(sequence: 1, interfaces: interfaces))
    #else
        let network = EgressFilter.Network(
            guestMAC: MACAddress("02:00:00:00:00:05")!, gateway: IPv4Address("192.168.65.1"),
            subnet: IPv4Subnet("192.168.65.0/24"), gatewayIPv6: IPv6Address("fd00:0:0:1::1"),
            ipv6Prefix: IPRange("fd00:0:0:1::/64"))
    #endif
    let made = filter.port(network: network, upstream: upstream.link)
    made.activate()
    upstream.waiting = [dhcpAck()]
    let buffers = (0..<4).map { _ in UnsafeMutableRawBufferPointer.allocate(byteCount: 65550, alignment: 1) }
    _ = made.link.read(buffers)
    for buffer in buffers { buffer.deallocate() }
    return (made.link, upstream, filter)
}

// Nanoseconds a frame, `frames` written in batches of 64 as the pumps do.
func measure(_ link: FrameLink, _ frames: [[UInt8]], repeats: Int) -> Double {
    let pointers = frames.map { frame -> UnsafeRawBufferPointer in
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: frame.count, alignment: 16)
        frame.withUnsafeBytes { buffer.copyMemory(from: $0) }
        return UnsafeRawBufferPointer(buffer)
    }
    defer { for pointer in pointers { pointer.deallocate() } }
    let start = DispatchTime.now().uptimeNanoseconds
    var count = 0
    for _ in 0..<repeats {
        var index = 0
        while index < pointers.count {
            let batch = Array(pointers[index..<min(index + 64, pointers.count)])
            link.write(batch)
            index += 64
            count += batch.count
        }
    }
    return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(count)
}

func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

let policies: [(String, EgressPolicy)] = [
    ("open", .open),
    ("allowlist", EgressPolicy(mode: .allowlist, rules: [try! EgressRule("0.0.0.0/0"), try! EgressRule("[::/0]")])),
]
let established = ipv4(lease, remote, protocolNumber: 6, tcp(40000, 443, flags: 0x10, payload: 1460))
for (label, policy) in policies {
    var tcpRuns: [Double] = []
    var udpRuns: [Double] = []
    var fragmentRuns: [Double] = []
    for _ in 0..<5 {
        let (link, _, filter) = makeFilter(policy)
        _ = measure(link, [ipv4(lease, remote, protocolNumber: 6, tcp(40000, 443, flags: 0x02, payload: 0))], repeats: 1)
        tcpRuns.append(measure(link, [established], repeats: 1_000_000))
        let (fresh, _, freshFilter) = makeFilter(policy)
        let flows = (0..<16_000).map { ipv4(lease, remote, protocolNumber: 17, udp(UInt16(20000 + $0), 9000)) }
        udpRuns.append(measure(fresh, flows, repeats: 1))
        let (fragments, _, fragmentFilter) = makeFilter(policy)
        fragmentRuns.append(measure(fragments, [laterFragment()], repeats: 1_000_000))
        let counts = [filter, freshFilter, fragmentFilter].map { $0.status() }
        precondition(counts[0].allowed >= 1 && counts[1].allowed >= 15_000, "the frames were decided: \(counts)")
        withExtendedLifetime((filter, freshFilter, fragmentFilter)) {}
    }
    print(
        String(
            format: "%@ tcp-established %.1f ns, udp-new %.1f ns, ipv6-later-fragment %.1f ns", label,
            median(tcpRuns), median(udpRuns), median(fragmentRuns)))
}

// The checks alone: the static never set and the IPv6 multicast UDP test on a frame's destination.
@inline(never) func neverAndQuote(_ frame: UnsafeRawBufferPointer) -> Bool {
    let etherType = UInt16(frame[12]) << 8 | UInt16(frame[13])
    if etherType == 0x0800 {
        let first = frame[30]
        return first == 0 || first == 127
    }
    guard etherType == 0x86DD else { return false }
    var high: UInt64 = 0
    var low: UInt64 = 0
    for index in 0..<8 { high = high << 8 | UInt64(frame[38 + index]) }
    for index in 8..<16 { low = low << 8 | UInt64(frame[38 + index]) }
    if high == 0, low <= 1 || low >> 32 == 0xFFFF { return true }
    if high >> 56 == 0xFF, high >> 48 & 0x0F == 1 { return true }
    return frame[20] == 17 && high >> 56 == 0xFF
}

for (label, frame) in [("tcp-established", established), ("ipv6-later-fragment", laterFragment())] {
    var runs: [Double] = []
    var hits = 0
    for _ in 0..<5 {
        frame.withUnsafeBytes { bytes in
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<10_000_000 where neverAndQuote(bytes) { hits += 1 }
            runs.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 10_000_000)
        }
    }
    print(String(format: "checks alone %@ %.2f ns (%d)", label, median(runs), hits))
}
