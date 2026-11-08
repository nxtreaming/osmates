// The guest's raw IPv6 probe and its host checks share the same packet construction.
public enum RawTCPProbe {
    public static let source = #"""
        import struct

        def checksum(data):
            if len(data) % 2:
                data += b"\0"
            total = sum(struct.unpack("!%dH" % (len(data) // 2), data))
            while total >> 16:
                total = (total & 0xFFFF) + (total >> 16)
            return ~total & 0xFFFF

        def peer_mss(options):
            index = 0
            while index < len(options):
                kind = options[index]
                if kind == 0:
                    break
                if kind == 1:
                    index += 1
                    continue
                if index + 1 >= len(options):
                    raise ValueError("truncated TCP option")
                length = options[index + 1]
                if length < 2 or index + length > len(options):
                    raise ValueError("invalid TCP option length")
                if kind == 2:
                    if length != 4:
                        raise ValueError("invalid MSS option")
                    mss = struct.unpack("!H", options[index + 2:index + 4])[0]
                    if mss == 0:
                        raise ValueError("zero MSS")
                    return mss
                index += length
            return 1220

        def segment(src, dst, sport, seq, ack, flags, payload=b""):
            header = struct.pack("!HHIIBBHHH", sport, 7331, seq & 0xFFFFFFFF, ack & 0xFFFFFFFF,
                                 5 << 4, flags, 65535, 0, 0)
            pseudo = src + dst + struct.pack("!I", len(header) + len(payload)) + b"\0\0\0\x06"
            value = checksum(pseudo + header + payload)
            return header[:16] + struct.pack("!H", value) + header[18:] + payload

        def packet(src, dst, sport, seq, ack, flags, payload=b""):
            body = segment(src, dst, sport, seq, ack, flags, payload)
            return struct.pack("!IHBB", 6 << 28, len(body), 6, 64) + src + dst + body

        def packets(src, dst, sport, seq, ack, flags, payload, mtu, mss):
            limit = min(mtu - 40 - 20, mss, 65535 - 20)
            if limit <= 0:
                raise ValueError("MTU or MSS leaves no TCP payload")
            for offset in range(0, len(payload), limit):
                yield packet(src, dst, sport, seq + offset, ack, flags, payload[offset:offset + limit])

        """#
}
