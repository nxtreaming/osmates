# Raw frames from a Linux guest toward the Mac, written with AF_PACKET as root (SF-12, ADR-0153).
# raw-frames.py <plan.json>: each frame of the plan is sent twice, 50 ms apart, to the Mac's MAC on the default
# route's interface, or to the IP destination's group MAC. Sources "v4", "v6" and "ll" are the guest's own; a payload
# is "<nonce> <label>". Prints one "sent <label>" line a frame, or "ra m=<M> o=<O> a=<A>" for a "ra" entry.
import json, os, socket, struct, subprocess, sys, time

def run(*args):
    return subprocess.run(args, capture_output=True, text=True).stdout

# The Mac is the subnet's first address on every vmnet network; a host-only network's DHCP names the guest itself as
# its router.
import ipaddress
words = run("ip", "-4", "-o", "addr", "show", "scope", "global").split()
interface = words[1]
gateway = str(ipaddress.ip_interface(words[3]).network.network_address + 1)
for attempt in range(10):
    subprocess.run(["ping", "-c", "1", "-W", "1", gateway], capture_output=True)
    neighbor = run("ip", "neigh", "show", gateway, "dev", interface).split()
    if "lladdr" in neighbor:
        break
    time.sleep(0.5)
mac_mac = bytes.fromhex(neighbor[neighbor.index("lladdr") + 1].replace(":", ""))
own_mac = bytes.fromhex(open(f"/sys/class/net/{interface}/address").read().strip().replace(":", ""))
addresses = run("ip", "-o", "addr", "show", "dev", interface).split("\n")
def own(prefix):
    for line in addresses:
        for word in line.split():
            if "/" in word and word.split("/")[0].startswith(prefix):
                return word.split("/")[0]
own4 = next(w.split("/")[0] for l in addresses for w in l.split() if "." in w and "/" in w)
sources = {"v4": own4, "v6": own("fd"), "ll": own("fe80")}

def checksum(data):
    if len(data) % 2: data += b"\0"
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total >> 16: total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF

def packed(address):
    return socket.inet_pton(socket.AF_INET6 if ":" in address else socket.AF_INET, address)

def group_mac(destination):
    raw = packed(destination)
    if len(raw) == 16 and raw[0] == 0xFF: return b"\x33\x33" + raw[12:]
    if len(raw) == 4 and 224 <= raw[0] <= 239: return b"\x01\x00\x5e" + bytes([raw[1] & 0x7F]) + raw[2:]
    if raw == b"\xff\xff\xff\xff": return b"\xff" * 6
    return mac_mac

def ip_packet(source, destination, protocol, payload, headers=b"", first=None):
    s, d = packed(source), packed(destination)
    if len(s) == 4:
        header = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), 1, 0, 64, protocol, 0, s, d)
        return header[:10] + struct.pack("!H", checksum(header)) + header[12:] + payload
    next_header = first if first is not None else protocol
    return struct.pack("!IHBB", 6 << 28, len(headers) + len(payload), next_header, 64) + s + d + headers + payload

def transport(source, destination, protocol, segment):
    s, d = packed(source), packed(destination)
    if len(s) == 4:
        pseudo = s + d + struct.pack("!BBH", 0, protocol, len(segment))
    else:
        pseudo = s + d + struct.pack("!IxxxB", len(segment), protocol)
    total = checksum(pseudo + segment)
    offset = {6: 16, 17: 6, 1: 2, 58: 2}[protocol]
    if protocol == 1: total = checksum(segment)
    return segment[:offset] + struct.pack("!H", total) + segment[offset + 2:]

def udp_segment(source, destination, sport, dport, data):
    segment = struct.pack("!HHHH", sport, dport, 8 + len(data), 0) + data
    return transport(source, destination, 17, segment)

def frame(entry):
    source = sources.get(entry["src"], entry["src"])
    destination = entry["dst"]
    data = entry.get("data", "").encode()
    kind = entry["kind"]
    six = ":" in destination
    if kind == "udp":
        packet = ip_packet(source, destination, 17, udp_segment(source, destination, entry.get("sport", 40000), entry["dport"], data))
    elif kind == "syn":
        segment = struct.pack("!HHIIBBHHH", entry.get("sport", 40001), entry["dport"], 1000, 0, 5 << 4, 2, 65535, 0, 0)
        packet = ip_packet(source, destination, 6, transport(source, destination, 6, segment))
    elif kind == "echo":
        message = struct.pack("!BBHHH", 128 if six else 8, 0, 0, 7, 1) + data
        packet = ip_packet(source, destination, 58 if six else 1, transport(source, destination, 58 if six else 1, message))
    elif kind in ("error", "fragerror"):
        quote = entry["quote"]
        quoted = ip_packet(quote["src"], quote["dst"], 17, udp_segment(quote["src"], quote["dst"], quote["sport"], quote["dport"], b"q"))
        quoted = quoted[: (48 if six else 28)]
        message = struct.pack("!BBHI", 1 if six else 3, 4 if six else 3, 0, 0) + quoted
        protocol = 58 if six else 1
        message = transport(source, destination, protocol, message)
        if kind == "fragerror":
            fragment = struct.pack("!BBHI", 60, 0, 0, 0x1234)
            options = bytes([58, 0, 1, 4, 0, 0, 0, 0])
            packet = ip_packet(source, destination, 58, message, headers=fragment + options, first=44)
        else:
            packet = ip_packet(source, destination, protocol, message)
    else:
        raise SystemExit(f"no kind {kind}")
    destination_mac = group_mac(destination) if entry.get("mac", "auto") == "auto" else mac_mac
    return destination_mac + own_mac + struct.pack("!H", 0x86DD if six else 0x0800) + packet

def advertisement():
    # A router solicitation, then the Mac's advertisement: its M and O flags and its prefixes' A flags (RFC 4861 4.2).
    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x86DD))
    sock.bind((interface, 0))
    solicit = transport(sources["ll"], "ff02::2", 58, struct.pack("!BBHI", 133, 0, 0, 0))
    packet = struct.pack("!IHBB", 6 << 28, len(solicit), 58, 255) + packed(sources["ll"]) + packed("ff02::2") + solicit
    sock.send(b"\x33\x33\x00\x00\x00\x02" + own_mac + b"\x86\xdd" + packet)
    sock.settimeout(5)
    end = time.time() + 5
    while time.time() < end:
        try:
            data = sock.recv(2048)
        except socket.timeout:
            break
        if data[20] == 58 and data[54] == 134:
            flags = data[59]
            prefixes = []
            cursor = 70
            while cursor + 2 <= len(data) and data[cursor + 1]:
                if data[cursor] == 3: prefixes.append((data[cursor + 3] >> 6) & 1)
                cursor += data[cursor + 1] * 8
            return f"ra m={flags >> 7} o={(flags >> 6) & 1} a={prefixes}"
    return "ra none"

plan = json.load(open(sys.argv[1]))
sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
sock.bind((interface, 0))
for entry in plan:
    if entry["kind"] == "ra":
        print(advertisement(), flush=True)
        continue
    bytes_out = frame(entry)
    for _ in range(2):
        sock.send(bytes_out)
        time.sleep(0.05)
    print("sent", entry.get("label", entry["dst"]), flush=True)
