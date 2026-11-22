import Foundation
import Testing

// The host-sleep step's capture in the guest, and its reading on the Mac (pktmon's filter, start, stop and etl2pcap
// pages on Microsoft Learn).
struct PacketCaptureTests {
    static let capture = PacketCapture(trace: #"C:\Users\Public\osmates-dhcp-1.etl"#)

    @Test func filtersDHCPAndARPBeforeItStarts() {
        #expect(
            Self.capture.start == [
                ["pktmon.exe", "filter", "remove"],
                ["pktmon.exe", "filter", "add", "OSMatesDHCPServer", "-t", "UDP", "-p", "67"],
                ["pktmon.exe", "filter", "add", "OSMatesDHCPClient", "-t", "UDP", "-p", "68"],
                ["pktmon.exe", "filter", "add", "OSMatesARP", "-d", "ARP"],
                [
                    "pktmon.exe", "start", "--capture", "--comp", "nics", "--pkt-size", "0", "--file-name",
                    #"C:\Users\Public\osmates-dhcp-1.etl"#,
                ],
            ])
        #expect(PacketCapture.stop == ["pktmon.exe", "stop"])
        #expect(PacketCapture.removeFilters == ["pktmon.exe", "filter", "remove"])
        #expect(PacketCapture().trace.hasPrefix(#"C:\Users\Public\osmates-dhcp-"#))
        #expect(PacketCapture().trace != PacketCapture().trace)
    }

    @Test func convertsItsOwnTraceBesideIt() {
        #expect(Self.capture.capture == #"C:\Users\Public\osmates-dhcp-1.pcapng"#)
        #expect(
            Self.capture.conversion == [
                "pktmon.exe", "etl2pcap", #"C:\Users\Public\osmates-dhcp-1.etl"#, "--out",
                #"C:\Users\Public\osmates-dhcp-1.pcapng"#,
            ])
    }

    // A pcapng as etl2pcap writes it, Ethernet frames in enhanced packet blocks: tcpdump names each DHCP message with
    // its type and each ARP frame, and leaves other traffic out.
    @Test func readsTheGuestsDHCPAndARPFrames() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "packet-capture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "host-sleep.pcapng")
        let guest: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]
        let mac: [UInt8] = [0x52, 0x54, 0x00, 0xab, 0xcd, 0xef]
        let frames = [
            Pcapng.dhcp(type: 3, from: guest, to: mac, source: [192, 168, 64, 3], destination: [192, 168, 64, 1]),
            Pcapng.tcp(from: guest, to: mac, source: [192, 168, 64, 3], destination: [1, 1, 1, 1]),
            Pcapng.dhcp(
                type: 1, from: guest, to: Array(repeating: 0xff, count: 6), source: [0, 0, 0, 0],
                destination: [255, 255, 255, 255]),
            Pcapng.arp(from: guest, sender: [192, 168, 64, 3], target: [192, 168, 64, 1]),
        ]
        try Pcapng.file(frames).write(to: file)

        let read = try PacketCapture.packets(in: file)

        let lines = read.split(separator: "\n").filter { !$0.hasPrefix(" ") && !$0.hasPrefix("\t") }
        #expect(lines.count == 3, "\(read)")
        #expect(read.contains("192.168.64.3.68 > 192.168.64.1.67"), "the unicast renew: \(read)")
        #expect(read.contains("DHCP-Message (53), length 1: Request"), "\(read)")
        #expect(read.contains("0.0.0.0.68 > 255.255.255.255.67"), "\(read)")
        #expect(read.contains("DHCP-Message (53), length 1: Discover"), "\(read)")
        #expect(read.contains("Request who-has 192.168.64.1 tell 192.168.64.3"), "\(read)")
        #expect(read.contains("52:54:00:12:34:56"), "the frames' addresses: \(read)")
        #expect(!read.contains("1.1.1.1"), "\(read)")
    }
}

// Little-endian pcapng of Ethernet frames, with an IPv4 checksum tcpdump checks and no UDP checksum.
enum Pcapng {
    // Bytes in order: pcapng's fields little-endian, the frames' big-endian.
    struct Bytes {
        var bytes: [UInt8] = []

        mutating func append(_ more: [UInt8]) { bytes.append(contentsOf: more) }
        mutating func zeros(_ count: Int) { bytes.append(contentsOf: repeatElement(0, count: count)) }
        mutating func little(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        mutating func little(_ value: UInt16) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        mutating func big(_ value: UInt16) { withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) } }
    }

    static func file(_ frames: [[UInt8]]) -> Data {
        var file = Bytes()
        var section = Bytes()
        section.little(UInt32(0x1A2B_3C4D))
        section.little(UInt16(1))
        section.little(UInt16(0))
        section.append(Array(repeating: 0xff, count: 8))
        block(0x0A0D_0D0A, section, into: &file)
        var interface = Bytes()
        interface.little(UInt16(1))
        interface.little(UInt16(0))
        // libpcap refuses a packet against a snapshot length of 0.
        interface.little(UInt32(262_144))
        block(1, interface, into: &file)
        for (index, frame) in frames.enumerated() {
            let stamp = UInt64(1_763_700_000 + index) * 1_000_000
            var packet = Bytes()
            packet.little(UInt32(0))
            packet.little(UInt32(stamp >> 32))
            packet.little(UInt32(truncatingIfNeeded: stamp))
            packet.little(UInt32(frame.count))
            packet.little(UInt32(frame.count))
            packet.append(frame)
            packet.zeros((4 - frame.count % 4) % 4)
            block(6, packet, into: &file)
        }
        return Data(file.bytes)
    }

    // DHCP `type` 1 is a broadcast Discover, 3 a Request from the client's address.
    static func dhcp(
        type: UInt8, from mac: [UInt8], to destinationMAC: [UInt8], source: [UInt8], destination: [UInt8]
    ) -> [UInt8] {
        var message = Bytes()
        message.append([1, 1, 6, 0, 0x39, 0x03, 0xf3, 0x26, 0, 0])
        message.append(type == 1 ? [0x80, 0] : [0, 0])
        message.append(type == 1 ? [0, 0, 0, 0] : source)
        message.zeros(12)
        message.append(mac)
        message.zeros(10 + 64 + 128)
        message.append([0x63, 0x82, 0x53, 0x63, 53, 1, type, 255])
        var udp = Bytes()
        udp.big(68)
        udp.big(67)
        udp.big(UInt16(8 + message.bytes.count))
        udp.zeros(2)
        udp.append(message.bytes)
        return ethernet(destinationMAC, mac, 0x0800) + ipv4(17, source, destination, udp.bytes)
    }

    static func tcp(from mac: [UInt8], to destinationMAC: [UInt8], source: [UInt8], destination: [UInt8]) -> [UInt8] {
        var segment = Bytes()
        segment.big(49152)
        segment.big(443)
        segment.zeros(8)
        segment.append([0x50, 0x02])
        segment.big(65535)
        segment.zeros(4)
        return ethernet(destinationMAC, mac, 0x0800) + ipv4(6, source, destination, segment.bytes)
    }

    static func arp(from mac: [UInt8], sender: [UInt8], target: [UInt8]) -> [UInt8] {
        var request = Bytes()
        request.big(1)
        request.big(0x0800)
        request.append([6, 4])
        request.big(1)
        request.append(mac)
        request.append(sender)
        request.zeros(6)
        request.append(target)
        return ethernet(Array(repeating: 0xff, count: 6), mac, 0x0806) + request.bytes
    }

    private static func ethernet(_ destination: [UInt8], _ source: [UInt8], _ type: UInt16) -> [UInt8] {
        var frame = Bytes()
        frame.append(destination)
        frame.append(source)
        frame.big(type)
        return frame.bytes
    }

    private static func ipv4(_ number: UInt8, _ source: [UInt8], _ destination: [UInt8], _ payload: [UInt8])
        -> [UInt8]
    {
        var header = Bytes()
        header.append([0x45, 0])
        header.big(UInt16(20 + payload.count))
        header.append([0, 0, 0, 0, 128, number, 0, 0])
        header.append(source)
        header.append(destination)
        var sum: UInt32 = 0
        for index in stride(from: 0, to: header.bytes.count, by: 2) {
            sum += UInt32(header.bytes[index]) << 8 | UInt32(header.bytes[index + 1])
        }
        while sum > 0xffff { sum = (sum & 0xffff) + (sum >> 16) }
        let checksum = ~UInt16(sum)
        header.bytes[10] = UInt8(checksum >> 8)
        header.bytes[11] = UInt8(checksum & 0xff)
        return header.bytes + payload
    }

    private static func block(_ type: UInt32, _ body: Bytes, into file: inout Bytes) {
        let length = UInt32(12 + body.bytes.count)
        file.little(type)
        file.little(length)
        file.append(body.bytes)
        file.little(length)
    }
}
