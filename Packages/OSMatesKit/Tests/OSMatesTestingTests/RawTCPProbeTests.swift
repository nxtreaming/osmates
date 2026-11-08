import Foundation
import OSMatesTesting
import Testing

struct RawTCPProbeTests {
    @Test func segmentsFitAndReassembleAcrossSequenceWrap() throws {
        let script =
            RawTCPProbe.source + #"""
                import socket
                src = socket.inet_pton(socket.AF_INET6, "fe80::1")
                dst = socket.inet_pton(socket.AF_INET6, "fe80::2")
                assert peer_mss(b"") == 1220
                assert peer_mss(b"\x01\x02\x04\x05\xb4\x00") == 1460
                assert peer_mss(b"\x03\x03\x07\x02\x04\x02\x00") == 512
                for options in [b"\x02", b"\x02\x01", b"\x02\x04\x00\x00"]:
                    try:
                        peer_mss(options)
                        raise AssertionError("accepted invalid MSS")
                    except ValueError:
                        pass
                for length in [1549, 200000]:
                    hello = bytes(index % 256 for index in range(length))
                    for mtu, mss in [(1500, 1460), (1280, 1220), (1500, 512), (9000, 1220)]:
                        seq, ack = 0xFFFFFFF0, 0x100000000
                        made = list(packets(src, dst, 45000, seq, ack, 0x18, hello, mtu, mss))
                        offset = 0
                        for data in made:
                            assert len(data) <= mtu
                            assert len(data) - 60 <= mss
                            assert struct.unpack("!H", data[4:6])[0] == len(data) - 40
                            tcp = data[40:]
                            assert struct.unpack("!II", tcp[4:12]) == ((seq + offset) & 0xFFFFFFFF, 0)
                            assert tcp[12:14] == b"\x50\x18"
                            pseudo = src + dst + struct.pack("!I", len(tcp)) + b"\0\0\0\x06"
                            assert checksum(pseudo + tcp) == 0
                            offset += len(data) - 60
                        assert b"".join(data[60:] for data in made) == hello
                """#
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-c", script]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let detail = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(String(decoding: detail, as: UTF8.self))")
    }
}
